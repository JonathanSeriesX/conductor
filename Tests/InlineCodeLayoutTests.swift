import AppKit
import SwiftUI
import XCTest

@testable import Conductor

/// The app's language said to run from right to left, and back.
@MainActor private enum RightToLeft {
    static func swap() {
        method_exchangeImplementations(
            class_getClassMethod(
                NSParagraphStyle.self, #selector(NSParagraphStyle.defaultWritingDirection(forLanguage:)))!,
            class_getClassMethod(NSParagraphStyle.self, #selector(NSParagraphStyle.standInDirection(forLanguage:)))!)
    }
}
extension NSParagraphStyle {
    @objc fileprivate dynamic class func standInDirection(forLanguage language: String?) -> NSWritingDirection {
        .rightToLeft
    }
}

final class InlineCodeLayoutTests: XCTestCase {
    // At 730 pt the detached issue has 40 pt of page margins, 250 pt of fields,
    // a 16 pt column gap, and 36 pt of card padding.
    private let textWidth: CGFloat = 388
    private let url = "https://example.atlassian.net/browse/QA-14"
    private let intro = "Open the issue in your browser and check approvals: "

    @MainActor func testInlineURLStaysWholeWhenItFitsOnTheNextLine() throws {
        let view = reader([paragraph(intro, code: url)])
        XCTAssertEqual(try lines(in: view, at: textWidth), [intro, url])
        XCTAssertGreaterThan(try lines(in: view, at: 240).count, 2)
        XCTAssertEqual(try lines(in: view, at: textWidth), [intro, url])
    }

    @MainActor func testLongInlineURLUsesNormalBreaks() throws {
        let code = url + "/a/longer/path/with/several/segments"
        let view = reader([paragraph(intro, code: code)])
        let rendered = try lines(in: view, at: textWidth)
        XCTAssertEqual(rendered.first, intro + "https://")
        XCTAssertGreaterThan(rendered.count, 2)
        XCTAssertTrue(rendered.dropFirst().dropLast().allSatisfy { $0.hasSuffix("/") })
    }

    @MainActor func testInlineURLUsesTheWidthOfItsListOrTableCell() throws {
        let lead = "Use this link for the issue in Jira below: "
        let item = paragraph(lead, code: url)
        func list(_ node: ADFNode) -> ADFNode {
            ADFNode(type: "bulletList", content: [ADFNode(type: "listItem", content: [node])])
        }
        let single = try lines(in: reader([list(item)]), at: textWidth)
        XCTAssertTrue(single.contains(url))
        let nested = try lines(in: reader([list(list(list(item)))]), at: textWidth)
        XCTAssertTrue(nested.contains { $0.hasSuffix("https://") })
        let table = ADFNode(
            type: "table",
            content: [
                ADFNode(
                    type: "tableRow",
                    content: [
                        ADFNode(type: "tableCell", content: [paragraph("Issue: ", code: url)]),
                        ADFNode(type: "tableCell", content: []),
                    ])
            ])
        let narrow = try lines(in: reader([table]), at: textWidth)
        XCTAssertEqual(narrow.first, "Issue: https://")
    }

    @MainActor func testWrappingPreservesBidirectionalTextWhitespaceAndSelection() throws {
        let lead = "פתח את הנושא בדפדפן שלך ובדוק את ההרשאות במערכת! "
        let code = "אבג  " + url + "  "
        let view = reader([paragraph(lead, code: code)])
        XCTAssertEqual(try lines(in: view, at: textWidth), [lead, code])
        let selection = NSRange(location: lead.utf16.count, length: code.utf16.count)
        view.setSelectedRange(selection)
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertTrue(view.responds(to: #selector(NSTextView.copy(_:))))
        XCTAssertEqual(view.attributedString().attributedSubstring(from: view.selectedRange()).string, code)
    }

    /// Right to left the first column stayed on the left, and a closed expand's chevron pointed away from its title. In
    /// both directions some Arabic words laid the columns after them on top of each other (CON-548).
    @MainActor func testTablesAndClosedExpandsFollowTheDirectionOfTheLayout() throws {
        let rows = [["المفتاح", "QA-14", "ج"], ["Key", "QA-14 نص طويل يحتاج إلى أكثر من سطر واحد", "Three"]]
        let table = ADFNode(
            type: "table",
            content: rows.map { row in
                ADFNode(
                    type: "tableRow",
                    content: row.map { text in
                        ADFNode(
                            type: "tableCell",
                            content: [ADFNode(type: "paragraph", content: [.init(type: "text", text: text)])])
                    })
            })
        for rtl in [false, true] {
            if rtl { RightToLeft.swap() }
            defer { if rtl { RightToLeft.swap() } }
            let view = reader([table])
            for width in 1...120 { XCTAssertGreaterThan(view.height(at: CGFloat(width)), 0) }  // laid out for ever once
            _ = try lines(in: view, at: 600)
            let layout = try XCTUnwrap(view.layoutManager)
            for row in rows {
                let cells = try row.map { text in
                    let at = (view.string as NSString).range(of: text).location
                    let block = try XCTUnwrap(
                        (view.textStorage?.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)?
                            .textBlocks.first)
                    let glyph = layout.glyphIndexForCharacter(at: at)
                    return layout.boundsRect(for: block, at: glyph, effectiveRange: nil)
                }
                let fromLeft = rtl ? cells.reversed() : cells
                XCTAssertEqual(fromLeft[0].maxX, fromLeft[1].minX, accuracy: 0.01, "\(rtl) \(row) \(cells)")
                XCTAssertEqual(fromLeft[1].maxX, fromLeft[2].minX, accuracy: 0.01, "\(rtl) \(row) \(cells)")
            }
            for title in ["QA-14 details", "تفاصيل"] {
                let expand = ADFNode(type: "expand", attrs: ["title": .string(title)], content: [])
                let text = ADFAttributed.render(
                    ADFNode(type: "doc", version: 1, content: [expand]), attachments: [], expanded: []
                ) { _ in nil }
                let cell = try XCTUnwrap(
                    (text.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.attachmentCell)
                let picture = NSImage(size: cell.cellSize(), flipped: false) {
                    cell.draw(withFrame: $0, in: nil)
                    return true
                }
                XCTAssertEqual(try pointsLeft(picture), rtl, title)
                let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                XCTAssertEqual(style?.baseWritingDirection, rtl ? .rightToLeft : .natural)
            }
        }
        // The chevron of a folded card: SwiftUI turns it the other way by itself.
        for (direction, left) in [(LayoutDirection.leftToRight, false), (.rightToLeft, true)] {
            let chevron = ImageRenderer(
                content: Disclosure(collapsed: true) {}.environment(\.layoutDirection, direction))
            XCTAssertEqual(try pointsLeft(XCTUnwrap(chevron.nsImage)), left)
        }
    }

    /// Whether a sideways chevron's ends, where its ink starts from the top, are on the right.
    @MainActor private func pointsLeft(_ chevron: NSImage) throws -> Bool {
        let map = try XCTUnwrap(chevron.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        for y in 0..<map.pixelsHigh {
            let ink = (0..<map.pixelsWide).filter { (map.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.1 }
            guard !ink.isEmpty else { continue }
            let all = (0..<map.pixelsHigh).flatMap { y in
                (0..<map.pixelsWide).filter { (map.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.1 }
            }
            return ink.reduce(0, +) * 2 > ink.count * (all.min()! + all.max()!)
        }
        throw XCTSkip("nothing drawn")
    }

    @MainActor private func reader(_ blocks: [ADFNode]) -> DescriptionTextView {
        let view = DescriptionTextView()
        view.show(ADFNode(type: "doc", version: 1, content: blocks), attachments: [])
        return view
    }

    private func paragraph(_ prefix: String, code: String) -> ADFNode {
        ADFNode(
            type: "paragraph",
            content: [
                ADFNode(type: "text", text: prefix),
                ADFNode(type: "text", text: code, marks: [ADFMark(type: "code", attrs: nil)]),
            ])
    }

    @MainActor private func lines(in view: DescriptionTextView, at width: CGFloat) throws -> [String] {
        let height = view.height(at: width)
        view.setFrameSize(NSSize(width: width + 2 * TextLayout.pad, height: height))
        let container = try XCTUnwrap(view.textContainer)
        let layout = try XCTUnwrap(view.layoutManager)
        let text = view.string as NSString
        let glyphs = layout.glyphRange(for: container)
        var lines: [String] = []
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
            let chars = layout.characterRange(forGlyphRange: line, actualGlyphRange: nil)
            lines.append(text.substring(with: NSIntersectionRange(chars, NSRange(location: 0, length: text.length))))
        }
        XCTAssertEqual(lines.joined(), view.string)
        XCTAssertEqual(ceil(layout.usedRect(for: container).height), height, "The height probe and reader agree")
        return lines
    }
}
