import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// twins.atlassian.net: a file's content URL redirects to its own Media Services id, or there is no network.
private final class TwinStub: StubProtocol {
    static let asked = Mutex<[String]>([])
    static let offline = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "twins.atlassian.net" }
    override func startLoading() {
        let id = request.url!.lastPathComponent
        Self.asked.withLock { $0.append("\(request.httpMethod ?? "") \(id)") }
        guard !Self.offline.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        answer("", status: 303, headers: ["Location": "https://api.media.atlassian.com/file/\(id)-aa/binary?token=t"])
    }
}

/// CON-518: a document names a picture by its file name and its Media Services id, and the issue's attachments have
/// the name alone. Two pictures of one name both showed, and opened, as the first.
@MainActor final class SameNameFileTests: XCTestCase {
    private var client: JiraClient!
    private var asked: [String] { TwinStub.asked.withLock { $0.sorted() } }

    override func setUp() async throws {
        TwinStub.asked.withLock { $0 = [] }
        TwinStub.offline.withLock { $0 = false }
        URLProtocol.registerClass(TwinStub.self)
        client = signedIn()
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(TwinStub.self)
        await DiskCache.drained()
        DiskCache.remove(client.account)
    }

    /// The same login with nothing in memory, as after a relaunch.
    private func signedIn() -> JiraClient {
        JiraClient(account: Account(site: URL(string: "https://twins.atlassian.net")!, email: "e", token: "t"))
    }

    private func picture(_ id: String, _ name: String = "image.png") -> Attachment {
        Attachment(
            id: id, filename: name, mimeType: "image/png", size: 1,
            content: client.account.site.appending(path: id), thumbnail: nil, created: .distantPast, author: nil)
    }

    private func document(_ ids: [String], name: String = "image.png") -> ADFNode {
        ADFNode(
            type: "doc", version: 1,
            content: ids.map { id in
                let media = ADFNode(
                    type: "media",
                    attrs: [
                        "type": .string("file"), "id": .string(id + "-aa"), "alt": .string(name),
                        "width": .number(300), "height": .number(200),
                    ])
                return ADFNode(type: "mediaSingle", content: [media])
            })
    }

    private func reader(_ doc: ADFNode, _ files: [Attachment]) -> DescriptionTextView {
        let view = DescriptionTextView()
        view.client = client
        view.show(doc, attachments: files)
        return view
    }

    private func cells(_ text: NSAttributedString?) -> [MediaCell] {
        var cells: [MediaCell] = []
        text?.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text?.length ?? 0)) { v, _, _ in
            if let c = (v as? NSTextAttachment)?.attachmentCell as? MediaCell { cells.append(c) }
        }
        return cells
    }
    private func files(_ view: NSTextView) -> [String?] { cells(view.textStorage).map { $0.file?.id } }

    func testEachPictureOfOneNameIsItsOwnFile() async {
        let view = reader(document(["11", "10"]), [picture("10"), picture("11"), picture("12", "other.png")])
        XCTAssertEqual(files(view), [nil, nil], "Shown before it is known which is which")
        await waitFor("never told apart") { files(view) == ["11", "10"] }
        XCTAssertEqual(asked, ["HEAD 10", "HEAD 11"], "Nothing for the file whose name is its own")
    }

    func testAnIssueWithoutSharedNamesAsksNothing() async throws {
        let pair = [picture("10", "a.png"), picture("11", "b.png")]
        let view = reader(
            ADFNode(
                type: "doc", version: 1,
                content: (document(["10"], name: "a.png").content ?? [])
                    + (document(["11"], name: "b.png").content ?? [])
            ), pair)
        XCTAssertEqual(files(view), ["10", "11"])
        // Two of one name that the text does not show cost nothing either.
        let other = reader(document(["10"], name: "a.png"), pair + [picture("12"), picture("13")])
        XCTAssertEqual(files(other), ["10"])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, [])
    }

    func testKnownFilesAreNotAskedAboutAgain() async {
        let (doc, pair) = (document(["11", "10"]), [picture("10"), picture("11")])
        // Two texts that want them at once share the answers.
        let both = [reader(doc, pair), reader(doc, pair)]
        await waitFor("never told apart") { both.allSatisfy { files($0) == ["11", "10"] } }
        XCTAssertEqual(asked, ["HEAD 10", "HEAD 11"])
        XCTAssertEqual(files(reader(doc, pair)), ["11", "10"], "Not at once on a second open")
        // The ids are queued for the disk as the answers land, which the texts can show a moment before.
        _ = await client.mediaIDs(of: pair)
        await waitFor("not saved") {
            (DiskCache.load([String: String].self, account: client.account, name: "media-ids") ?? [:]).count == 2
        }
        client = signedIn()
        XCTAssertEqual(client.account.mediaIDs, [:])
        let relaunched = reader(doc, pair)
        await waitFor("not read from disk") { files(relaunched) == ["11", "10"] }
        XCTAssertEqual(asked, ["HEAD 10", "HEAD 11"], "A relaunch asked again")
    }

    func testAPictureNobodyCanTellApartIsNoFile() async throws {
        TwinStub.offline.withLock { $0 = true }
        let (doc, pair) = (document(["11"]), [picture("10"), picture("11")])
        let view = reader(doc, pair)
        await waitFor("not asked") { asked == ["HEAD 10", "HEAD 11"] }
        try await Task.sleep(for: .milliseconds(200))
        let cell = try XCTUnwrap(cells(view.textStorage).first as? ImageCell)
        XCTAssertNil(cell.file)
        XCTAssertNil(cell.picture)
        XCTAssertEqual(cell.cellSize(), NSSize(width: 520, height: 346), "The box of a picture still loading")
        XCTAssertEqual(asked.count, 2, "Asked over and over")
        // Opened again with the network back.
        TwinStub.offline.withLock { $0 = false }
        let again = reader(doc, pair)
        await waitFor("never told apart") { files(again) == ["11"] }
        XCTAssertEqual(cells(again.textStorage).first?.cellSize(), cell.cellSize(), "The text under it moved")
    }

    /// With its twin deleted a file's name is its own again, but a text that names the deleted one does not mean it.
    func testAFileDoesNotStandInForItsDeletedTwin() async {
        let pair = [picture("10"), picture("11")]
        let view = reader(document(["11", "10"]), pair)
        await waitFor("never told apart") { files(view) == ["11", "10"] }
        view.show(document(["11", "10"]), attachments: [pair[0]])
        XCTAssertEqual(files(view), [nil, "10"])
        // All known and none of them: a file the issue does not have, not one still to come.
        let gone = reader(document(["99"]), pair)
        XCTAssertEqual(cells(gone.textStorage).map { "\(type(of: $0))" }, ["ChipCell"])
    }

    func testAFileOnItsWayUpLeavesItsTwinShown() {
        var upload = picture(PendingID.new())
        upload.content = URL(filePath: "image.png")
        XCTAssertEqual(files(reader(document(["10"]), [picture("10"), upload])), ["10"])
    }

    /// Server's wiki markup names a file by its name alone.
    func testANodeWithoutAnIDGoesByItsName() {
        var doc = document(["10"])
        doc.content?[0].content?[0].attrs?["id"] = nil
        XCTAssertEqual(files(reader(doc, [picture("10"), picture("11")])), ["10"])
    }

    func testACommentAsksOnceItsRowComesUp() async throws {
        let frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: frame)
        let thread = CommentThreadView(frame: frame)
        thread.client = client
        scroll.documentView = thread
        window.contentView = scroll
        let comments = (1...60).map { n in
            Comment(
                id: "\(n)", author: nil, body: n == 60 ? document(["11", "10"]) : .document(markdown: "Comment \(n)"),
                created: .distantPast, updated: .distantPast, parentId: nil)
        }
        thread.update(
            comments: comments, newestFirst: false, attachments: [picture("10"), picture("11")], meID: nil,
            editingID: nil, replyingTo: nil, editor: { _, _ in AnyView(EmptyView()) },
            replier: { _, _ in AnyView(EmptyView()) })
        thread.layoutSubtreeIfNeeded()
        // The idle pass builds every comment's text, this one's too.
        await waitFor("not measured") { thread.unmeasured == 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, [], "Asked for a comment nobody has scrolled to")

        thread.setFrameSize(NSSize(width: 600, height: thread.height))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: thread.height - 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        func body() -> NSTextView? {
            thread.subviews.compactMap { $0 as? CommentRowView }.first { $0.key?.id == "60" }?
                .subviews.lazy.compactMap { $0 as? NSTextView }.first
        }
        await waitFor("never told apart") {
            thread.layoutSubtreeIfNeeded()
            return body().map(files) == ["11", "10"]
        }
        XCTAssertEqual(asked, ["HEAD 10", "HEAD 11"])
    }
}
