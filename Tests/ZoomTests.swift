import SwiftUI
import XCTest

@testable import Conductor

@MainActor final class ZoomTests: XCTestCase {
    func testReadingSizeBounds() {
        XCTAssertEqual(AppZoom.scale(-10), 1)
        XCTAssertEqual(AppZoom.scale(100), 1)
        XCTAssertEqual(AppZoom.scale(110), 1.1)
        XCTAssertEqual(13 * AppZoom.scale(240), 29.9, accuracy: 0.001)
    }

    func testSplitLeavesRoomForLongToolbarTitlesAndPreview() {
        XCTAssertEqual(AppZoom.listWidth(title: 320, scale: 1), 470)
        XCTAssertEqual(AppZoom.listWidth(title: 320, scale: 1.5), 705)
        XCTAssertEqual(AppZoom.splitScale(width: 1870, title: 270), 1.87)
        for width: CGFloat in [1100, 1300, 1520, 1650, 1870, 2300] {
            for title: CGFloat in [220, 270, 320, AppZoom.titleLimit] {
                let fit = AppZoom.splitScale(width: width, title: title)
                let list = AppZoom.listWidth(title: title, scale: fit)
                XCTAssertGreaterThanOrEqual(fit, 1)
                XCTAssertGreaterThanOrEqual(list, (title + 150) * AppZoom.toolbarScale(fit))
                XCTAssertEqual(list + 580 * fit, width, accuracy: 0.01)
            }
        }
    }

    func testSearchUsesTheSpaceBetweenTheIssueActionsAndTheWindowEdge() throws {
        XCTAssertNil(AppZoom.compactSearchWidth(preview: 0, scale: 1))
        XCTAssertNil(AppZoom.compactSearchWidth(preview: 600, scale: 1))
        XCTAssertNil(AppZoom.compactSearchWidth(preview: 910, scale: 1.5))
        XCTAssertEqual(AppZoom.compactSearchWidth(preview: 710, scale: 1.87), 325)
        for percent in stride(from: 100, through: 230, by: 10) {
            let scale = AppZoom.scale(percent)
            let preview = 380 * scale
            let field = try XCTUnwrap(AppZoom.compactSearchWidth(preview: preview, scale: scale))
            let zoom = AppZoom.toolbarScale(scale)
            XCTAssertGreaterThanOrEqual(field, 260)
            // A jump from 1400 to 1100 pt with the editor focused used to
            // push Refresh behind the overflow chevron on Sequoia and Tahoe.
            let slot = 36 * zoom + (zoom > 1 ? 16 : 0)
            XCTAssertLessThanOrEqual(field + 2 * slot + 32, preview)
        }
    }

    func testCompactToolbarSearchRestoresActionsOnEscapeAndBlur() async throws {
        @MainActor final class Toolbar: NSObject, NSToolbarDelegate {
            let item = NSSearchToolbarItem(itemIdentifier: .init("search"))
            func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
                [item.itemIdentifier]
            }
            func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
                [item.itemIdentifier]
            }
            func toolbar(
                _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                willBeInsertedIntoToolbar flag: Bool
            ) -> NSToolbarItem? { item }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 260),
            styleMask: [.titled, .resizable, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let delegate = Toolbar()
        defer {
            window.close()
            withExtendedLifetime(delegate) {}
        }
        window.toolbarStyle = .unified
        let bar = NSToolbar(identifier: "compactSearchTest")
        bar.delegate = delegate
        window.toolbar = bar
        let view = SearchFieldTruncation.Applier()
        let field = delegate.item.searchField
        var expanded = false
        view.onExpansion = { expanded = $0 }
        view.compactWidth = 278
        window.contentView?.addSubview(view)
        window.contentView?.addSubview(NSTableView())
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(field.isHiddenOrHasHiddenAncestor)
        for escape in [false, true] {
            delegate.item.beginSearchInteraction()
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertTrue(expanded)
            XCTAssertNotNil(field.currentEditor())
            if escape {
                XCTAssertEqual(field.currentEditor()?.string, "project = QA")
                XCTAssertTrue(window.escapeEditor { view.query = "" })
                XCTAssertEqual(view.query, "")
            } else {
                view.query = "project = QA"
                field.stringValue = view.query
                window.focusList()
            }
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertFalse(expanded)
            XCTAssertNil(field.currentEditor())
            XCTAssertTrue(field.isHiddenOrHasHiddenAncestor)
        }
        view.compactWidth = nil
        view.apply()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)

        // A search started in a wide window is still active as a filter when
        // selecting a result opens the preview and leaves only a button's room.
        delegate.item.beginSearchInteraction()
        try await Task.sleep(for: .milliseconds(450))
        view.query = "project = QA"
        field.stringValue = view.query
        window.focusList()
        try await Task.sleep(for: .milliseconds(450))
        view.compactWidth = 278
        view.apply()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(expanded)
        XCTAssertTrue(field.isHiddenOrHasHiddenAncestor)
        delegate.item.beginSearchInteraction()
        view.focused = true
        view.apply()
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(expanded)
        XCTAssertEqual(field.currentEditor()?.string, "project = QA")
    }

    func testReadingPreferenceSeedsOnlyANewInstallation() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preference = "UIPreferredContentSizeCategoryName"
        for (category, expected) in [
            ("L", 100), ("XL", 110), ("XXL", 120), ("XXXL", 130),
            ("AccessibilityM", 150), ("AccessibilityL", 180), ("AccessibilityXL", 220),
            ("AccessibilityXXL", 230), ("AccessibilityXXXL", 230), ("unknown", 100),
        ] {
            defaults.removeObject(forKey: AppZoom.key)
            defaults.set("UICTContentSizeCategory" + category, forKey: preference)
            AppZoom.setInitialZoom(in: defaults, domain: domain)
            XCTAssertEqual(defaults.integer(forKey: AppZoom.key), expected, category)
        }
        defaults.set("UICTContentSizeCategoryAccessibilityXXXL", forKey: preference)
        for manual in [100, 140] {
            defaults.set(manual, forKey: AppZoom.key)
            AppZoom.setInitialZoom(in: defaults, domain: domain)
            XCTAssertEqual(defaults.integer(forKey: AppZoom.key), manual)
        }
        defaults.removeObject(forKey: AppZoom.key)
        defaults.set(true, forKey: "NSQuitAlwaysKeepsWindows")
        AppZoom.setInitialZoom(in: defaults, domain: domain)
        XCTAssertNil(defaults.object(forKey: AppZoom.key))
    }

    func testNativeWindowButtonsGrowWithoutOverlapAndResetOnRemoval() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        let frames = buttons.map(\.frame)
        let bounds = buttons.map(\.bounds)
        let probe = ZoomResolution.Probe()
        window.contentView?.addSubview(probe)
        for factor in [1.1, 1.5, 2.3, 1.8] {
            probe.factor = factor
            probe.update()
            for (i, button) in buttons.enumerated() {
                if #available(macOS 26, *) {
                    XCTAssertEqual(button.frame.midX, frames[i].midX * AppZoom.toolbarScale(factor), accuracy: 0.01)
                    XCTAssertGreaterThan(button.frame.width, frames[i].width)
                } else {
                    XCTAssertEqual(button.frame.size, frames[i].size)
                    XCTAssertEqual(button.layer?.affineTransform().a, AppZoom.toolbarScale(factor))
                }
                XCTAssertEqual(button.frame.midY, frames[i].midY)
                XCTAssertEqual(button.bounds.origin, bounds[i].origin)
                XCTAssertEqual(button.bounds.width, bounds[i].width, accuracy: 0.000001)
                XCTAssertEqual(button.bounds.height, bounds[i].height, accuracy: 0.000001)
                if i > 0 { XCTAssertFalse(button.frame.intersects(buttons[i - 1].frame)) }
            }
        }
        probe.removeFromSuperview()
        XCTAssertEqual(buttons.map(\.frame), frames)
        XCTAssertEqual(buttons.map(\.bounds), bounds)
    }

    func testToolbarReservesSpaceAndSpreadsTheWindowButtons() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar(identifier: "toolbarZoomTest")
        window.layoutIfNeeded()
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        let frames = buttons.map(\.frame)
        let height = window.frame.height - window.contentLayoutRect.maxY
        let probe = ZoomResolution.Probe()
        window.contentView?.addSubview(probe)
        for scale in [1.1, 1.5, 2.3, 1.2] {
            probe.factor = scale
            probe.update()
            window.layoutIfNeeded()
            probe.update()
            let inset = window.frame.height - window.contentLayoutRect.maxY
            XCTAssertEqual(inset, height + AppZoom.toolbarExtra(scale), accuracy: 1)
            for (i, button) in buttons.enumerated() {
                let frame = button.convert(button.bounds, to: nil)
                XCTAssertEqual(window.frame.height - frame.midY, inset / 2, accuracy: 1)
                guard i > 0 else { continue }
                XCTAssertGreaterThan(button.frame.minX - buttons[i - 1].frame.maxX, frames[i].minX - frames[i - 1].maxX)
            }
        }
        // A tab bar under the toolbar drew them down by half its height (CON-526).
        let tabs = NSTitlebarAccessoryViewController()
        tabs.layoutAttribute = .bottom
        tabs.view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 36))
        let tops = buttons.map { window.frame.height - $0.convert($0.bounds, to: nil).midY }
        window.addTitlebarAccessoryViewController(tabs)
        window.layoutIfNeeded()
        probe.update()
        for (button, top) in zip(buttons, tops) {
            XCTAssertEqual(window.frame.height - button.convert(button.bounds, to: nil).midY, top, accuracy: 1)
        }
        tabs.removeFromParent()
        probe.removeFromSuperview()
        window.layoutIfNeeded()
        XCTAssertTrue(window.titlebarAccessoryViewControllers.isEmpty)
        XCTAssertEqual(window.frame.height - window.contentLayoutRect.maxY, height)
        XCTAssertEqual(buttons.map(\.frame), frames)
    }

    func testReleasingWindowWithZoomStillActive() {
        let probe = ZoomResolution.Probe()
        weak var owner: NSWindow?
        autoreleasepool {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            owner = window
            window.contentView?.addSubview(probe)
            probe.factor = 2.3
            probe.update()
            XCTAssertTrue(probe.window === window)
        }
        XCTAssertNil(owner)
        XCTAssertNil(probe.window)
    }

    func testResetClearsOnlyTheRoundingErrorAtTheTop() {
        final class Page: NSView {
            override var isFlipped: Bool { true }
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scroll.documentView = Page(frame: NSRect(x: 0, y: 0, width: 300, height: 1000))
        let clip = scroll.contentView
        let top = -scroll.contentInsets.top
        for offset in [1.0, 40.0] {
            clip.setBoundsOrigin(NSPoint(x: 0, y: top + offset))
            XCTAssertEqual(clip.bounds.minY, top + offset)
            ZoomResolution.Probe.alignTop(in: scroll, pixel: 1)
            XCTAssertEqual(clip.bounds.minY, offset == 1 ? top : top + offset)
        }
    }

    private func size(_ view: some View, width: CGFloat = 1100) -> CGSize {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        host.safeAreaRegions = []
        _ = host.view
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    func testZoomReflowsBeforeScaling() {
        let row = ViewThatFits(in: .horizontal) {
            Color.clear.frame(width: 300, height: 40)
            Color.clear.frame(width: 160, height: 80)
        }
        let original = size(row, width: 400)
        XCTAssertEqual(size(row.interfaceZoom(1), width: 400), original)
        XCTAssertEqual(size(row.interfaceZoom(1.1), width: 400), CGSize(width: 330, height: 44))
        XCTAssertEqual(size(row.interfaceZoom(2), width: 400), CGSize(width: 320, height: 160))
    }

    /// The page of a draft deleted from its own window has nothing to draw until Drafts lets its selection go: the
    /// zoom around it then had no subview to measure, and the app crashed (CON-504).
    func testADraftDeletedWhileShownLeavesAnEmptyPage() {
        let request = CreateRequest()
        Drafts.shared.set(CreateDraft(request: request, summary: "Selected"))
        defer { Drafts.shared.removeCreate(request.id) }
        let page = SettledMinimum { DraftDetail(selection: .constant(.create(request.id))).interfaceZoom(1) }
        let host = NSHostingView(rootView: page.environment(Session(accounts: [])))
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 600, height: 400), styleMask: .titled, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.orderFrontRegardless()
        func scrolls(_ view: NSView) -> Int {
            (view is NSScrollView ? 1 : 0) + view.subviews.reduce(0) { $0 + scrolls($1) }
        }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        }
        settle()
        XCTAssertGreaterThan(scrolls(host), 0, "the draft's page")
        Drafts.shared.removeCreate(request.id)
        settle()
        XCTAssertEqual(scrolls(host), 0, "nothing left of it")
    }

    func testFormFitsScreenInBothDirections() {
        let limit = CGSize(width: 1200, height: 720)
        XCTAssertEqual(AppZoom.fitting(2.3, size: CGSize(width: 640, height: 300), limit: limit), 1.875)
        XCTAssertEqual(AppZoom.fitting(2.3, size: CGSize(width: 640, height: 480), limit: limit), 1.5)
        XCTAssertEqual(AppZoom.fitting(1, size: CGSize(width: 640, height: 480), limit: limit), 1)
    }

    func testAccountAndSettingsWindowsScaleAsAUnit() {
        let session = Session(accounts: [])
        func check(_ view: some View) {
            let form = view.environment(session)
            let normal = size(form)
            XCTAssertGreaterThan(normal.width, 0)
            XCTAssertGreaterThan(normal.height, 0)
            XCTAssertEqual(size(form.interfaceZoom(1)), normal)
            let large = size(form.interfaceZoom(2))
            XCTAssertEqual(large.width, normal.width * 2, accuracy: 1)
            XCTAssertEqual(large.height, normal.height * 2, accuracy: 1)
        }
        check(LoginView(isSheet: true))
        check(SettingsView())
    }
}
