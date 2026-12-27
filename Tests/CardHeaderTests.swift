import AppKit
import SwiftUI
import XCTest

@testable import Conductor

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
