import SwiftUI
import XCTest

@testable import Conductor

/// TextKit's proxies for the files in a text answer only AppKit's original accessibility API, and none of the
/// NSAccessibility protocol's role, label or press. Its selectors, declared here because AppKit's own are deprecated.
@objc private protocol AttachmentProxy {
    @objc(accessibilityAttributeValue:) func proxyValue(_ attribute: NSAccessibility.Attribute) -> Any?
    @objc(accessibilityActionNames) func proxyActions() -> [NSAccessibility.Action]
    @objc(accessibilityPerformAction:) func proxyPerform(_ action: NSAccessibility.Action)
}

@MainActor final class CommentAccessibilityTests: XCTestCase {
    func testCommentActionsAndAuthorInAccessibilityTree() throws {
        let author = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"owner","displayName":"QA Author"}"#.utf8))
        let (window, thread) = fixture()
        defer { window.close() }
        let comment = comment("1", author: author)
        show([comment], in: thread, meID: author.accountId)

        let elements = NSAccessibility.unignoredChildren(from: [thread]).compactMap {
            $0 as? any NSAccessibilityProtocol
        }
        let buttons = elements.filter { $0.accessibilityRole() == .button }
        let labels = ["Reply", "Edit", "Delete"].map { String(localized: String.LocalizationValue($0)) }
        XCTAssertEqual(buttons.compactMap { $0.accessibilityLabel() }, labels)
        XCTAssertEqual(
            elements.count {
                $0.accessibilityLabel() == author.displayName
                    || $0.accessibilityValue() as? String == author.displayName
            }, 1)
        XCTAssertFalse(elements.contains { $0.accessibilityRole() == .image }, "The author's name labels the avatar")

        var actions: [String] = []
        thread.onReply = { actions.append("reply \($0)") }
        thread.onEdit = { actions.append("edit \($0.id)") }
        thread.onDelete = { actions.append("delete \($0.id)") }
        for button in buttons { XCTAssertTrue(button.accessibilityPerformPress()) }
        XCTAssertEqual(actions, ["reply 1", "edit 1", "delete 1"])
    }

    func testJumpKeepsATallCommentAndItsReplyButtonInView() throws {
        let (window, thread) = fixture()
        defer { window.close() }
        let scroll = try XCTUnwrap(thread.enclosingScrollView)
        var comments = (1...250).map { comment(String($0)) }
        comments[125].body = .document(markdown: String(repeating: "A paragraph.\n\n", count: 10))
        show(comments, in: thread)
        thread.setFrameSize(NSSize(width: thread.frame.width, height: thread.height))
        thread.layoutSubtreeIfNeeded()

        // All rows before the target are one line high, including those still waiting for the idle pass.
        let first = try XCTUnwrap(thread.subviews.compactMap { $0 as? CommentRowView }.first { $0.key?.id == "1" })
        let lineHeight = first.frame.height
        let y = 125 * (lineHeight + CommentThreadView.spacing)
        XCTAssertGreaterThan(thread.unmeasured, 125)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        thread.layoutSubtreeIfNeeded()

        let row = try XCTUnwrap(thread.subviews.compactMap { $0 as? CommentRowView }.first { $0.key?.id == "126" })
        XCTAssertEqual(row.frame.minY, y, accuracy: 0.5)
        XCTAssertGreaterThan(row.frame.height, lineHeight)
        let reply = try XCTUnwrap(
            NSAccessibility.unignoredChildren(from: [row]).compactMap {
                $0 as? any NSAccessibilityProtocol
            }.first { $0.accessibilityRole() == .button })
        var target: String?
        thread.onReply = { target = $0 }
        XCTAssertTrue(reply.accessibilityPerformPress())
        XCTAssertEqual(target, "126")
    }

    func testInlineFilesHaveNamesAndCanBePreviewedFromAccessibilityTree() throws {
        let file = Attachment(
            id: "1", filename: "QA notes.pdf", mimeType: "application/pdf", size: 12,
            content: try XCTUnwrap(URL(string: "https://fixtures.invalid/notes.pdf")), created: .now, author: nil)
        let (window, thread) = fixture()
        defer { window.close() }
        let media = [file.filename, "Missing screenshot.png"].map {
            ADFNode(type: "media", attrs: ["type": .string("file"), "alt": .string($0)])
        }
        var comment = comment("1")
        comment.body = ADFNode(
            type: "doc", version: 1,
            content: [
                ADFNode(type: "paragraph", content: [ADFNode(type: "text", text: "QA note")]),
                ADFNode(type: "mediaSingle", content: media),
            ])
        show([comment], in: thread, attachments: [file])

        let body = try XCTUnwrap(
            NSAccessibility.unignoredChildren(from: [thread]).compactMap { $0 as? NSTextView }.first)
        XCTAssertTrue((body.accessibilityValue() ?? "").contains("QA note"))
        var previews: [Attachment] = []
        thread.onPreview = { previews.append($0) }
        let elements = (body.accessibilityChildren() ?? []).map { $0 as AnyObject }
        func name(_ element: AnyObject) -> String? {
            element.accessibilityLabel?() ?? element.proxyValue?(.description) as? String
        }
        let missing = try XCTUnwrap(elements.first { name($0) == "Missing screenshot.png" })
        XCTAssertEqual(missing.proxyValue?(.role) as? String, NSAccessibility.Role.image.rawValue)
        XCTAssertEqual(missing.proxyActions?(), [])
        let preview = try XCTUnwrap(elements.first { name($0) == file.filename })
        XCTAssertEqual(preview.proxyValue?(.role) as? String, NSAccessibility.Role.button.rawValue)
        XCTAssertEqual(preview.proxyActions?(), [.press])
        XCTAssertFalse(try XCTUnwrap(preview.accessibilityFrame?()).isEmpty)
        let range = NSRange(location: 0, length: (body.string as NSString).length)
        let text = try XCTUnwrap(body.accessibilityAttributedString(for: range))
        var inline: [String] = []
        text.enumerateAttribute(.accessibilityAttachment, in: range) { value, _, _ in
            if let value, let label = name(value as AnyObject) { inline.append(label) }
        }
        XCTAssertEqual(inline, [file.filename, "Missing screenshot.png"])
        preview.proxyPerform?(.press)
        XCTAssertEqual(previews, [file])

        show([], in: thread)
        preview.proxyPerform?(.press)
        XCTAssertEqual(previews, [file], "A reused row no longer owns the preview")
    }

    private func fixture() -> (NSWindow, CommentThreadView) {
        let frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: frame)
        let thread = CommentThreadView(frame: frame)
        thread.client = JiraClient(
            account: Account(site: URL(string: "https://fixture.atlassian.net")!, email: "fixture", token: "fixture"))
        scroll.documentView = thread
        window.contentView = scroll
        return (window, thread)
    }

    private func comment(_ id: String, author: JiraUser? = nil) -> Comment {
        let created = Date(timeIntervalSince1970: 0)
        return Comment(
            id: id, author: author, body: .document(markdown: "QA comment \(id)"), created: created, updated: created,
            parentId: nil)
    }

    private func show(
        _ comments: [Comment], in thread: CommentThreadView, meID: String? = nil, attachments: [Attachment] = []
    ) {
        thread.update(
            comments: comments, newestFirst: false, attachments: attachments, meID: meID, editingID: nil,
            replyingTo: nil, editor: { _, _ in AnyView(EmptyView()) }, replier: { _, _ in AnyView(EmptyView()) })
        thread.layoutSubtreeIfNeeded()
    }
}
