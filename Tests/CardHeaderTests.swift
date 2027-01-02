import AppKit
import SwiftUI
import XCTest

@testable import Conductor

/// Keyboard navigation said to be on, as System Settings has it, until the block returned is called: SwiftUI's buttons
/// then take the keyboard.
@MainActor func keyboardNavigation() throws -> () -> Void {
    let button: AnyClass = try XCTUnwrap(NSClassFromString("SwiftUI.KeyViewProxy"))
    let asked = try XCTUnwrap(class_getInstanceMethod(button, #selector(getter: NSResponder.acceptsFirstResponder)))
    let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
    let was = method_setImplementation(asked, imp_implementationWithBlock(yes))
    return { method_setImplementation(asked, was) }
}

/// A key pressed and let go in `w`, which stands in for the key window, past the app's key monitors as a real one.
@MainActor func keyStroke(_ characters: String, _ code: UInt16, in w: NSWindow) {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
        NSApp.sendEvent(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: w.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }
}

private struct FoldingCard: View {
    let width: CGFloat
    @State private var collapsed = false

    var body: some View {
        GlassCard(
            title: "Unteraufgaben", detail: "• 4 Aufgaben",
            accessory: AnyView(Text("• sortiert nach Status ↑").font(.subheadline)),
            hint: "• ⇧⌘N zum Hinzufügen", collapsed: $collapsed
        ) { Color.clear.frame(height: 40) }
        .frame(width: width, height: 200, alignment: .top)
    }
}

@MainActor final class CardHeaderTests: XCTestCase {
    func testHintTakesItsOwnLineOnlyWhenNeeded() {
        let card = GlassCard(
            title: "Unteraufgaben", detail: "• 4 Aufgaben",
            accessory: AnyView(Button("• sortiert nach Status ↑") {}.buttonStyle(.plain).font(.subheadline)),
            hint: "• ⇧⌘N zum Hinzufügen", collapsed: .constant(false)
        ) { EmptyView() }
        checkLayout(card)
    }

    func testEmptyCardKeepsItsHintAndMessage() {
        checkLayout(
            GlassCard(
                title: "Arbeitsprotokoll", hint: "• ⌥⌘L zum Protokollieren", empty: "Keine Arbeit protokolliert"
            ) { EmptyView() })
    }

    /// The chevron took no keyboard focus, only clicks (CON-550). Narrow, the header's second line goes as the card
    /// folds, and the focus stays on the chevron all the same.
    func testTheChevronTakesTheKeyboardAndFoldsTheCard() async throws {
        let off = try keyboardNavigation()
        defer { off() }
        for width in [680.0, 332] {
            let card = SpokenWindow(FoldingCard(width: width))
            defer { card.close() }
            let (open, closed) = (String(localized: "Collapse"), String(localized: "Expand"))
            XCTAssertEqual(card.element(open)?.accessibilityRole?(), .button)
            card.window.makeKeyAndOrderFront(nil)
            KeyWindow.stand(in: card.window)
            defer { KeyWindow.stand(in: nil) }
            card.window.makeFirstResponder(nil)
            for (name, character, code, state) in [
                ("Tab", "\t", 48, open), ("Space", " ", 49, closed), ("Return", "\r", 36, open),
                ("Enter", "\u{3}", 76, closed),
            ] as [(String, String, UInt16, String)] {
                keyStroke(character, code, in: card.window)
                await waitFor("\(width): no chevron to \(state) with the keyboard after \(name)") {
                    card.element(state)?.isAccessibilityFocused?() == true
                }
                try await Task.sleep(for: .milliseconds(200))  // the button hears of its focus in the next updates
            }
        }
    }

    /// Space scrolled the page though a control on it had the keyboard, which never heard of the key.
    func testSpaceScrollsThePageUnlessAControlHasTheKeyboard() throws {
        final class Key: NSWindow { override var isKeyWindow: Bool { true } }
        final class Page: NSView { override var isFlipped: Bool { true } }
        final class Control: NSView { override var acceptsFirstResponder: Bool { true } }
        let was = Motion.forced
        Motion.forced = true  // there at once
        defer { Motion.forced = was }
        let window = Key(
            contentRect: NSRect(x: -30000, y: -30000, width: 400, height: 300), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let content = Page(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        scroll.documentView = content
        window.contentView = scroll
        let text = NSTextView()
        text.isEditable = false
        for (view, scrolls) in [(PageKeyView(), true), (Control(), false), (text, true)] as [(NSView, Bool)] {
            content.addSubview(view)
            XCTAssertTrue(window.makeFirstResponder(view))
            scroll.contentView.scroll(to: .zero)
            NSApp.sendEvent(
                try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: " ",
                        charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
            XCTAssertEqual(scroll.contentView.bounds.minY > 0, scrolls, "\(type(of: view))")
        }
    }

    private func checkLayout(_ card: some View) {
        let host = NSHostingController(rootView: card)
        host.sizingOptions = []
        host.safeAreaRegions = []
        _ = host.view
        func measure(_ width: CGFloat) -> CGFloat {
            let size = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(size.width, width)
            return size.height
        }
        let wide = measure(680)
        // The sidebar and gutters take 308 points in a standalone issue window.
        XCTAssertGreaterThan(measure(422), wide)
        XCTAssertGreaterThanOrEqual(measure(332), measure(422))
        XCTAssertEqual(measure(680), wide)
    }
}
