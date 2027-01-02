import SwiftUI
import XCTest

@testable import Conductor

final class FallingTicketsTests: XCTestCase {
    func testAddingAndRemovingPapersKeepsEverySurvivorInPlace() throws {
        let a = IssueTarget(accountID: UUID(), key: "QA-14")
        let b = IssueTarget(accountID: UUID(), key: "QA-14")
        let c = IssueTarget(accountID: b.accountID, key: "QA-17")
        let pair = TicketSlots().placing([a, b])
        let first = try XCTUnwrap(pair.places[a])
        let second = try XCTUnwrap(pair.places[b])
        XCTAssertNotEqual(first.index, second.index)
        XCTAssertLessThan(first.delay, second.delay)
        let more = pair.placing([a, b, c])
        XCTAssertEqual(more.places[a], first)
        XCTAssertEqual(more.places[b], second)
        XCTAssertEqual(more.places[c]?.delay, 0)
        let fewer = more.placing([b, c])
        XCTAssertEqual(fewer.places[b], second)
        XCTAssertEqual(fewer.places[c], more.places[c])
        XCTAssertNil(fewer.places[a])
        XCTAssertEqual(fewer.placing([b, c, a]).places[a]?.index, first.index)
    }

    func testSelectAllCapsOnlyTheArtworkAndBackfillsHoles() {
        let account = UUID()
        let ids = (1...18).map { IssueTarget(accountID: account, key: "QA-\($0)") }
        let all = TicketSlots().placing(ids)
        XCTAssertEqual(all.places.count, 15)
        XCTAssertEqual(Set(all.places.values.map(\.index)), Set(0..<15))
        XCTAssertEqual(all.placing(ids), all)
        let fewer = all.placing(Array(ids.dropFirst()))
        XCTAssertEqual(fewer.places.count, 15)
        XCTAssertEqual(fewer.places[ids[15]]?.index, all.places[ids[0]]?.index)
        for id in ids[1..<15] { XCTAssertEqual(fewer.places[id], all.places[id]) }
    }

    @MainActor func testReduceMotionShowsBothAccountColoursImmediatelyInANarrowPreview() throws {
        let was = Motion.forced
        defer { Motion.forced = was }
        Motion.forced = true
        let tickets = [Color.red, .blue].map {
            SelectionTicket(
                id: IssueTarget(accountID: UUID(), key: "QA-14"), account: "Site", color: $0, summary: "", done: false)
        }
        let renderer = ImageRenderer(content: FallingTickets(tickets: tickets).frame(width: 300, height: 164))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        var red = 0
        var blue = 0
        for y in stride(from: 0, to: image.pixelsHigh, by: 6) {
            for x in stride(from: 0, to: image.pixelsWide, by: 6) {
                guard let ink = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), ink.alphaComponent > 0.9 else {
                    continue
                }
                if ink.redComponent - ink.blueComponent > 0.3 { red += 1 }
                if ink.blueComponent - ink.redComponent > 0.3 { blue += 1 }
            }
        }
        XCTAssertGreaterThan(red, 20)
        XCTAssertGreaterThan(blue, 20)
    }
}
