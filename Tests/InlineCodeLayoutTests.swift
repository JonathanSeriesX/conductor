import AppKit
import XCTest

@testable import Conductor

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
