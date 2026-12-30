import SwiftUI
import XCTest

@testable import Conductor

@MainActor final class AccessibilityTests: XCTestCase {
    private func issue(_ key: String) throws -> Issue {
        let json = #"""
            {"id":"\#(key)","key":"\#(key)","fields":{"summary":"Keyboard test",
            "status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"priority":{"id":"3","name":"Medium"}}}
            """#
        return try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
    }

    func testSpokenRowIncludesStatusAssigneePriorityAndSite() throws {
        var card = try issue("QA-14")
        XCTAssertEqual(
            card.spokenLabel(site: "Personal"),
            "QA-14, Keyboard test, To Do, \(String(localized: "Unassigned")), Medium, Task, Personal")
        card.fields.assignee = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"1","displayName":"QA Author"}"#.utf8))
        card.fields.priority = nil
        XCTAssertEqual(card.spokenLabel(), "QA-14, Keyboard test, To Do, QA Author, Task")
    }

    func testMovesUseTheVisibleNeighborsAndNeverCrossSwimlanesWhenRanking() throws {
        let cards = try ["QA-1", "QA-2", "QA-3"].map { try issue($0) }
        let lanes = [
            Swimlanes.Lane(id: "one", title: "", issues: [cards[0]], columns: [[cards[0]], []]),
            Swimlanes.Lane(
                id: "two", title: "", issues: Array(cards.dropFirst()), columns: [Array(cards.dropFirst()), []]),
        ]
        XCTAssertNil(BoardView.destination("QA-2", .rank(-1), lanes: lanes))
        XCTAssertNil(BoardView.destination("QA-2", .column(-1), lanes: lanes))
        XCTAssertNil(BoardView.destination("QA-3", .rank(1), lanes: lanes))
        XCTAssertNil(BoardView.destination("QA-4", .column(1), lanes: lanes))
        let right = try XCTUnwrap(BoardView.destination("QA-2", .column(1), lanes: lanes))
        XCTAssertEqual(right.column, 1, "An empty column still accepts a card")
        XCTAssertNil(right.slot)
        let down = try XCTUnwrap(BoardView.destination("QA-2", .rank(1), lanes: lanes)?.slot)
        XCTAssertEqual(down.other, "QA-3")
        XCTAssertFalse(down.before)
        let up = try XCTUnwrap(BoardView.destination("QA-3", .rank(-1), lanes: lanes)?.slot)
        XCTAssertEqual(up.other, "QA-2")
        XCTAssertTrue(up.before)
    }

    func testCommentButtonsAcceptSpaceAndReturnOncePerPress() throws {
        let button = SymbolButton("pencil", label: "Edit", help: "Edit")
        var count = 0
        button.action = { count += 1 }
        XCTAssertTrue(button.acceptsFirstResponder)
        XCTAssertFalse(button.focusRingMaskBounds.isEmpty)
        for code: UInt16 in [49, 36, 76] {
            for held in [false, true] {
                button.keyDown(
                    with: try XCTUnwrap(
                        NSEvent.keyEvent(
                            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: held,
                            keyCode: code)))
            }
        }
        XCTAssertEqual(count, 3)
        button.isHidden = true
        XCTAssertFalse(button.accessibilityPerformPress())
        XCTAssertEqual(count, 3)
    }

    func testSelectionContrastInBothAppearances() throws {
        func luminance(_ color: NSColor) -> CGFloat {
            guard let rgb = color.usingColorSpace(.sRGB),
                let space = CGColorSpace(name: CGColorSpace.linearSRGB).flatMap({
                    NSColorSpace(cgColorSpace: $0)
                }),
                let c = rgb.usingColorSpace(space)
            else {
                XCTFail("Could not resolve color")
                return .nan
            }
            return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        }

        // Compare resolved colours in linear sRGB independently of the app’s threshold calculation.
        func contrast(_ ink: NSColor, on fill: NSColor) -> CGFloat {
            let a = luminance(ink)
            let b = luminance(fill)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }

        for name in [
            NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                XCTAssertGreaterThanOrEqual(
                    contrast(NSColor(Color.selectionText), on: NSColor(Color.selectionBackground)), 4.5)
                XCTAssertGreaterThanOrEqual(contrast(NSColor(Color.warningText), on: .controlBackgroundColor), 4.5)
                let colors: [NSColor] = [
                    // The yellow accent as rendered by macOS, distinct from systemYellow.
                    NSColor(srgbRed: 225 / 255, green: 172 / 255, blue: 21 / 255, alpha: 1),
                    NSColor(srgbRed: 209 / 255, green: 158 / 255, blue: 0, alpha: 1),
                    .selectedContentBackgroundColor, .systemYellow, .systemBlue, .systemRed, .systemGreen,
                    .systemPurple, .systemOrange, .systemPink, .systemGray, .black, .white,
                    NSColor(srgbRed: 0.46, green: 0.46, blue: 0.46, alpha: 1),
                ]
                for background in colors {
                    let ratio = contrast(background.selectionInk, on: background)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name), \(background)")
                }
            }
        }
    }
}
