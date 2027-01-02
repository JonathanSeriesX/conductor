import Synchronization
import XCTest

@testable import Conductor

/// Jira with one text, which each write replaces: an issue's description and its comment 9.
private final class OneTextStub: StubProtocol {
    static let text = Mutex<String>("null")
    static let writes = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool {
        ["one-text.atlassian.net", "one-text.invalid"].contains(request.url?.host())
    }
    override func startLoading() {
        if request.httpMethod == "PUT" {
            let (body, fields) = (sent, #"{"fields":{"description":"#)
            let text = String(decoding: body, as: UTF8.self)
            Self.writes.withLock { $0.append(text) }
            let start = text.hasPrefix(fields) ? fields.count : #"{"body":"#.count
            Self.text.withLock { $0 = String(text.dropFirst(start).dropLast(text.hasPrefix(fields) ? 2 : 1)) }
            return answer("{}")
        }
        let text = Self.text.withLock { $0 }
        answer(
            request.url!.path().contains("/comment/")
                ? #"{"id":"9","body":\#(text),"created":"2027-01-01T10:00:00.000+0000","updated":"2027-01-01T10:00:00.000+0000"}"#
                : #"{"id":"1","key":"QA-1","fields":{"description":\#(text)}}"#)
    }
}

/// An edit changes what was edited and nothing else (CON-527).
final class LosslessTests: XCTestCase {
    private func text(_ s: String, _ marks: ADFMark...) -> ADFNode { text(s, marks) }
    private func text(_ s: String, _ marks: [ADFMark]) -> ADFNode {
        ADFNode(type: "text", text: s, marks: marks.isEmpty ? nil : marks)
    }
    private func node(_ type: String, _ attrs: [String: JSONValue]? = nil, _ content: ADFNode...) -> ADFNode {
        ADFNode(type: type, attrs: attrs, content: content)
    }
    private func p(_ content: ADFNode...) -> ADFNode { ADFNode(type: "paragraph", content: content) }
    private func doc(_ content: ADFNode...) -> ADFNode { ADFNode(type: "doc", version: 1, content: content) }
    private func item(_ content: ADFNode...) -> ADFNode { ADFNode(type: "listItem", content: content) }
    private func picture(_ id: String, _ name: String) -> ADFNode {
        node(
            "mediaSingle", ["layout": .string("wide"), "width": .number(66.5)],
            ADFNode(
                type: "media",
                attrs: [
                    "type": .string("file"), "id": .string(id), "collection": .string(""), "alt": .string(name),
                    "width": .number(800),
                ]))
    }
    private let underline = ADFMark(type: "underline", attrs: nil)
    private let red = ADFMark(type: "textColor", attrs: ["color": .string("#ff5630")])

    /// One of everything, with attributes Markdown has no place for.
    private var rich: ADFNode {
        let mention = ADFNode(
            type: "mention",
            attrs: [
                "id": .string("a1"), "text": .string("@Ivan K"), "localId": .string("m"), "accessLevel": .string(""),
            ])
        let status = ADFNode(
            type: "status", attrs: ["text": .string("IN REVIEW"), "color": .string("blue"), "localId": .string("s")])
        let card = ADFNode(type: "inlineCard", attrs: ["url": .string("https://x.atlassian.net/browse/QA-1")])
        return doc(
            node("heading", ["level": .number(2), "localId": .string("h")], text("The plan")),
            p(
                text("Ask "), mention, text(" about the "), text("colour", red, underline), text(" of "), status,
                text(", see "), card, text(" first "),
                ADFNode(type: "emoji", attrs: ["shortName": .string(":custom:"), "id": .string("e1")])),
            picture("f1", "image.png"), p(), picture("f2", "image.png"),
            node(
                "panel", ["panelType": .string("warning")], p(text("Mind the gap")),
                node("bulletList", nil, item(p(text("first thing"))), item(p(text("second thing"))))),
            node(
                "table",
                ["layout": .string("full-width"), "localId": .string("t"), "isNumberColumnEnabled": .bool(true)],
                node("tableRow", nil, node("tableHeader", ["colwidth": .array([.number(120)])], p(text("Name")))),
                node(
                    "tableRow", nil,
                    node("tableCell", ["background": .string("#deebff")], p(text("alpha")), p(text("beta")))),
                node("tableRow", nil, node("tableCell", nil, node("bulletList", nil, item(p(text("gamma"))))))),
            ADFNode(
                type: "extension",
                attrs: [
                    "extensionType": .string("com.acme"), "extensionKey": .string("chart"), "parameters": .object([:]),
                ]),
            node("codeBlock", ["language": .string("swift"), "uniqueId": .string("c")], text("let a = 1\nlet b = 2")),
            node(
                "blockquote", nil, p(text("quoted words")), p(text("more of them"))),
            node(
                "expand", ["title": .string("More")],
                node(
                    "orderedList", ["order": .number(3)],
                    item(p(text("three")), node("bulletList", nil, item(p(text("nested"))))), item(p(text("four"))))))
    }

    private func edited(
        _ document: ADFNode, _ change: (String) -> String, file: StaticString = #filePath, line: UInt = #line
    ) -> (document: ADFNode, lost: Bool) {
        var mentions: [String: String] = [:]
        let before = document.editorMarkdown(mentions: &mentions)
        let after = change(before)
        XCTAssertNotEqual(before, after, "the edit missed", file: file, line: line)
        return document.editing(markdown: after, mentions: mentions)
    }

    private func replacing(_ old: String, _ new: String) -> (String) -> String {
        { $0.replacingOccurrences(of: old, with: new) }
    }

    /// The document with one text changed, wherever that stands.
    private func changing(_ n: ADFNode, _ old: String, _ new: String) -> ADFNode {
        var n = n
        n.text = n.text?.replacingOccurrences(of: old, with: new)
        n.content = n.content?.map { changing($0, old, new) }
        return n
    }

    func testNothingTypedIsNothingChanged() {
        var mentions: [String: String] = [:]
        let markdown = rich.editorMarkdown(mentions: &mentions)
        XCTAssertEqual(rich.editing(markdown: markdown, mentions: mentions).document, rich)
        // Every block read anew, as an edit at both ends has it.
        let (again, lost) = rich.editing(markdown: "\n" + markdown + "\n", mentions: mentions)
        XCTAssertEqual(again, rich)
        XCTAssertFalse(lost)
        for stand in ["(image: image.png)", "(image: image.png, 2)", "(extension: chart)", "IN REVIEW"] {
            XCTAssertTrue(markdown.contains(stand), stand)
        }
    }

    func testATypoChangesItsOwnWordAlone() {
        for (old, new) in [
            ("plan", "plans"), ("Ask", "Asks"), ("about", "abuot"), ("colour", "color"), (" of ", " in "),
            ("first ", "fist "), ("gap", "gaps"), ("second", "secnd"), ("Name", "Names"), ("alpha", "alhpa"),
            ("beta", "betta"), ("gamma", "gama"), ("let b", "let c"), ("quoted", "qouted"), ("more of", "more off"),
            ("three", "thre"), ("nested", "nestled"), ("four", "for"),
        ] {
            let (document, lost) = edited(rich, replacing(old, new))
            XCTAssertEqual(document, changing(rich, old, new), old)
            XCTAssertFalse(lost, old)
        }
    }

    func testBlocksComeAndGoAroundTheOthers() {
        let all = rich.content!
        func blocks(_ change: (String) -> String) -> [ADFNode] { edited(rich, change).document.content! }
        XCTAssertEqual(
            blocks(replacing("(image: image.png)\n\n", "")), [all[0], all[1]] + all[3...], "the first picture goes")
        XCTAssertEqual(blocks(replacing("## The plan", "## The plan\n\nNew")), [all[0], p(text("New"))] + all[1...])
        XCTAssertEqual(blocks { "Top\n\n" + $0 }, [p(text("Top"))] + all)
        XCTAssertEqual(blocks { $0 + "\n\nEnd" }, all + [p(text("End"))])
        // Moved, and still the same.
        let moved = blocks {
            $0.replacingOccurrences(of: "(extension: chart)\n\n", with: "") + "\n\n(extension: chart)"
        }
        XCTAssertEqual(moved, all.filter { $0.type != "extension" } + all.filter { $0.type == "extension" })
        // An item in the panel's list, a row in the table: the panel and the other rows keep what they have.
        let panel = blocks(replacing("- second thing", "- second thing\n- third thing"))[5]
        XCTAssertEqual(panel.attrs, all[5].attrs)
        XCTAssertEqual(panel.content?[0], all[5].content?[0])
        XCTAssertEqual(panel.content?[1].content?.count, 3)
        let table = blocks { text in
            text.components(separatedBy: "\n").flatMap { $0.contains("alpha") ? [$0, "| delta |"] : [$0] }
                .joined(separator: "\n")
        }[6]
        XCTAssertEqual(table.attrs, all[6].attrs)
        XCTAssertEqual(table.content?.count, 4)
        XCTAssertEqual(table.content?.first, all[6].content?.first)
        XCTAssertEqual(table.content?[1], all[6].content?[1])
        XCTAssertEqual(table.content?.last, all[6].content?.last)
        XCTAssertEqual(edited(rich) { _ in "" }.document.content, [])
    }

    func testFormattingAddedKeepsTheRest() {
        let line = doc(p(text("plain "), text("lined", underline), text(" end")))
        XCTAssertEqual(
            edited(line, replacing("end", "**end**")).document,
            doc(
                p(text("plain "), text("lined", underline), text(" "), text("end", ADFMark(type: "strong", attrs: nil)))
            ))
        XCTAssertEqual(
            edited(line, replacing("lined", "**lined**")).document.content?[0].content?[1].marks?.map(\.type),
            ["underline", "strong"])
        let title = edited(rich, replacing("## The plan", "### The plan")).document.content![0]
        XCTAssertEqual(title.attrs, ["level": .number(3), "localId": .string("h")])
        // A link's other attributes stay as its address changes.
        let link = ADFMark(type: "link", attrs: ["href": .string("https://a.b/c"), "title": .string("T")])
        XCTAssertEqual(
            edited(doc(p(text("here", link))), replacing("a.b/c", "a.b/d")).document.content?[0].content?[0].marks,
            [ADFMark(type: "link", attrs: ["href": .string("https://a.b/d"), "title": .string("T")])])
    }

    /// Text that stands for markup is written back from that, so an edit has to reach it.
    func testAnEditReachesTheMarkupItsTextStandsFor() {
        func file(_ name: String, _ source: String?) -> ADFNode {
            doc(p(text("see "), text(name, source.map { [ADFMark(type: "wiki", attrs: ["wiki": .string($0)])] } ?? [])))
        }
        XCTAssertEqual(
            edited(file("log.txt", "[^log.txt]"), replacing("log", "logs")).document, file("logs.txt", "[^logs.txt]"))
        XCTAssertEqual(edited(file("QA-1", "[x]"), replacing("QA-1", "QA-2")).document, file("QA-2", nil))
    }

    /// A stand-in cut out goes with its node; one broken is only text, and the editor says so before it saves.
    func testABrokenStandInIsSaid() {
        XCTAssertFalse(edited(rich, replacing("(extension: chart)\n\n", "")).lost)
        let (document, lost) = edited(rich, replacing("(extension: chart)", "(extension: cha"))
        XCTAssertTrue(lost)
        XCTAssertEqual(document.content?[7], p(text("(extension: cha")))
        XCTAssertEqual(document.content?[2], rich.content?[2])

        var mentions: [String: String] = [:]
        let broken = rich.editorMarkdown(mentions: &mentions).replacingOccurrences(
            of: "(extension: chart)", with: "(ext")
        var session = EditSession(base: rich)
        XCTAssertNil(session.save(broken, mentions: mentions, over: rich))
        XCTAssertEqual(session.lossy, broken)
        XCTAssertNotNil(session.save(broken, mentions: mentions, over: rich), "told once, it goes ahead")
    }

    func testWordsTypedBesideAStandInGetAParagraph() {
        let (document, lost) = edited(rich, replacing("(image: image.png)", "(image: image.png) as shown"))
        XCTAssertFalse(lost)
        XCTAssertEqual(
            document.content, rich.content![...2] + [p(text("as shown"))] + rich.content![3...])
        // A picture in a list stays there as the words around it change.
        let list = doc(node("bulletList", nil, item(p(text("one")), picture("f", "a.png")), item(p(text("two")))))
        for (old, new) in [("one", "ones"), ("two", "too")] {
            XCTAssertEqual(edited(list, replacing(old, new)).document, changing(list, old, new))
        }
    }

    // MARK: Two edits

    private func merged(_ mine: (String) -> String, _ theirs: (ADFNode) -> ADFNode, over: Bool = false) throws
        -> ADFNode
    {
        let now = theirs(rich)
        return try DocumentEdit(base: rich, edited: edited(rich, mine).document, over: over ? now : nil).merged(
            into: now)
    }

    func testAnEditGoesIntoWhatJiraHasByNow() throws {
        let mine = changing(rich, "gap", "gaps")
        // Another block, another item of the same list, a block of its own.
        for (old, new) in [("plan", "plans"), ("second", "last"), ("three", "3")] {
            XCTAssertEqual(
                try merged(replacing("gap", "gaps")) { self.changing($0, old, new) }, changing(mine, old, new), old)
        }
        let added = try merged(replacing("gap", "gaps")) { n in
            var n = n
            n.content?.insert(self.p(self.text("Theirs")), at: 0)
            n.content?.removeLast()
            return n
        }
        XCTAssertEqual(added.content, [p(text("Theirs"))] + mine.content!.dropLast())
        XCTAssertEqual(try merged(replacing("gap", "gaps")) { $0 }, mine)
    }

    func testBothInOnePlaceIsAConflict() throws {
        let theirs = { self.changing($0, "gap", "step") }
        XCTAssertThrowsError(try merged(replacing("gap", "gaps"), theirs)) {
            XCTAssertEqual(($0 as? EditConflict)?.current, theirs(rich))
        }
        // Told of it, the user saves over that one place.
        let over = try merged(replacing("gap", "gaps"), { self.changing(theirs($0), "plan", "plans") }, over: true)
        XCTAssertEqual(over, changing(changing(rich, "gap", "gaps"), "plan", "plans"))
        XCTAssertThrowsError(try merged(replacing("gap", "gaps")) { _ in .empty }, "they took it out")

        var mentions: [String: String] = [:]
        let text = rich.editorMarkdown(mentions: &mentions).replacingOccurrences(of: "gap", with: "gaps")
        var session = EditSession(base: rich)
        session.check(text, mentions: mentions, with: rich)
        XCTAssertFalse(session.isConflict)
        session.check(text, mentions: mentions, with: changing(rich, "plan", "plans"))
        XCTAssertFalse(session.isConflict)
        session.check(text, mentions: mentions, with: theirs(rich))
        XCTAssertTrue(session.isConflict)
        XCTAssertEqual(session.save(text, mentions: mentions, over: theirs(rich))?.over, theirs(rich))
    }

    /// The name the app gives a file is not sent, and makes no conflict.
    func testAGivenFileNameStaysHere() throws {
        let file = { (attrs: [String: JSONValue]) in
            self.doc(self.node("mediaGroup", nil, ADFNode(type: "media", attrs: attrs)), self.p(self.text("words")))
        }
        let jira = file(["type": .string("file"), "id": .string("m1")])
        let named = jira.namingFiles(["m1": "data.json"])
        XCTAssertEqual(named.content?[0].content?[0].attr("alt"), "data.json")
        XCTAssertEqual(named.asSent, jira)
        let edit = DocumentEdit(base: named, edited: edited(named, replacing("words", "word")).document)
        XCTAssertEqual(try edit.merged(into: jira), changing(jira, "words", "word"))
        XCTAssertEqual(
            jira.namingFiles(["m1": "data.json"]).withoutFiles, doc(p(text("(image: data.json)")), p(text("words"))))
    }

    func testASaveGoesIntoJirasCopyOrNotAtAll() async throws {
        URLProtocol.registerClass(OneTextStub.self)
        defer { URLProtocol.unregisterClass(OneTextStub.self) }
        func json(_ n: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(n), as: UTF8.self) }
        for (host, base, wiki) in [
            ("one-text.atlassian.net", rich, false),
            ("one-text.invalid", try server(markup.joined(separator: "\r\n")), true),
        ] {
            let c = JiraClient(account: Account(site: URL(string: "https://\(host)")!, email: "e", token: "t"))
            func sent(_ n: ADFNode) throws -> String { wiki ? try json(n.attr("wiki")!) : try json(n) }
            func theirs(_ old: String, _ new: String) throws -> ADFNode {
                wiki
                    ? try server(base.attr("wiki")!.replacingOccurrences(of: old, with: new))
                    : changing(base, old, new)
            }
            let edit = DocumentEdit(base: base, edited: edited(base, replacing("gap", "step")).document)
            for save in [
                { try await c.editDescription("QA-1", edit) }, { try await c.updateComment("QA-1", id: "9", edit) },
            ] {
                OneTextStub.writes.withLock { $0 = [] }
                OneTextStub.text.withLock { [text = try! sent(theirs("alpha", "omega"))] in $0 = text }
                try await save()
                let now = try JSONDecoder().decode(ADFNode.self, from: Data(OneTextStub.text.withLock { $0 }.utf8))
                XCTAssertEqual(
                    wiki ? now.attr("wiki") : now.plainText,
                    try {
                        let both = try theirs("alpha", "omega")
                        return wiki
                            ? both.attr("wiki")!.replacingOccurrences(of: "gap", with: "step")
                            : changing(both, "gap", "step").plainText
                    }())
                // The same words changed there: nothing is written.
                OneTextStub.writes.withLock { $0 = [] }
                OneTextStub.text.withLock { [text = try! sent(theirs("gap", "edge"))] in $0 = text }
                do {
                    try await save()
                    XCTFail("written over")
                } catch { XCTAssertTrue(error is EditConflict, "\(error)") }
                XCTAssertEqual(OneTextStub.writes.withLock { $0.count }, 0)
            }
        }
    }

    // MARK: Drafts

    func testADraftKeepsTheDocument() throws {
        var draft = IssueDraft()
        (draft.description, draft.descriptionBase) = ("text", rich)
        (draft.editingComment, draft.editBase) = ("9", try server("h1. One\r\n\r\n{color:red}two{color}"))
        let back = try JSONDecoder().decode(IssueDraft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(back, draft)
        // One from before.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        (old["descriptionBase"], old["editBase"]) = (nil, nil)
        let older = try JSONDecoder().decode(IssueDraft.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(older.descriptionBase)
        XCTAssertEqual(older.description, "text")
    }

    // MARK: Server

    private func server(_ wiki: String) throws -> ADFNode {
        try JSONDecoder().decode(ADFNode.self, from: JSONEncoder().encode(wiki))
    }

    private let markup = [
        "h2. The *plan*", "Some text right under it,", "on two lines \\- with [a link|https://a.b/c|tip].", "", "",
        "- a dash", "- another {color:#ff0000}red{color} word", "", "* star", "** deeper", "# one", "", "----",
        "||Name||Value||", "|alpha | {{code}} |", "|beta|!pic.png|thumbnail!|",
        "{panel:title=Mind|bgColor=#fff}", "the gap", "", "* in a panel", "{panel}",
        "{code:title=A.java|borderStyle=solid}",
        "int a;", "", "int b;", "{code}", "{quote}", "said so", "{quote}", "", "[~admin] did it  ", "",
        "!shot.png|width=300!", "",
    ]

    func testChunksAreAllOfTheMarkup() throws {
        for end in ["\n", "\r\n"] {
            let wiki = markup.joined(separator: end)
            let lines = WikiRewriter.lines(wiki)
            XCTAssertEqual(lines.joined(separator: "\n"), wiki)
            let chunks = WikiRewriter(names: [:]).chunks(lines)
            XCTAssertEqual(chunks.flatMap(\.blocks), try server(wiki).content)
            XCTAssertGreaterThan(chunks.count, 10)
            var between = Set(lines.indices)
            for c in chunks { between.subtract(c.lines) }
            XCTAssertTrue(between.allSatisfy { lines[$0].allSatisfy(\.isWhitespace) })
        }
    }

    func testAnEditRewritesItsOwnLine() throws {
        for end in ["\n", "\r\n"] {
            let wiki = markup.joined(separator: end)
            let document = try server(wiki).namingMentions(["admin": "Jane Roe"])
            func wikiAfter(_ old: String, _ new: String) -> String? {
                edited(document, replacing(old, new)).document.attr("wiki")
            }
            for (old, new) in [
                ("plan", "plans"), ("two lines", "two line"), ("a link", "the link"), ("another", "other"),
                ("deeper", "deep"), ("alpha", "alhpa"), ("the gap", "the step"), ("in a panel", "on a panel"),
                ("int b", "int c"), ("said", "says"), ("did it", "did that"),
            ] {
                XCTAssertEqual(wikiAfter(old, new), wiki.replacingOccurrences(of: old, with: new), old)
            }
            // A new item gets a line; the panel it is in keeps its colour and the other blocks their text.
            XCTAssertEqual(
                wikiAfter("- in a panel", "- in a panel\n- and more"),
                wiki.replacingOccurrences(of: "* in a panel", with: "* in a panel\(end)* and more"))
            XCTAssertEqual(
                wikiAfter("## The", "New\n\n## The"), "New\(end)\(end)" + wiki, "a block of its own above all others")
        }
    }

    /// With no empty line after it, Jira puts what follows a list's item into the item: its tags stay all the same.
    func testWhatRunsIntoAListKeepsItsMarkup() throws {
        let wiki = "# one\n{panel:bgColor=#fff}\nthe gap\n{panel}\n{quote}\nsaid so\n{quote}"
        for (old, new, now) in [("gap", "gaps", "gaps"), ("gap", "**gap**", "*gap*"), ("said", "says", "says")] {
            let (document, lost) = edited(try server(wiki), replacing(old, new))
            XCTAssertEqual(document.attr("wiki"), wiki.replacingOccurrences(of: old, with: now))
            XCTAssertFalse(lost)
        }
    }

    /// Blocks in one line: one that comes or goes breaks the line there, and the others stay as they were typed (CON-575).
    func testBlocksInOneLineKeepTheirMarkup() throws {
        // «…» is the line, ¦ where one block of it ends.
        for sample in [
            "h2. Top\n«See the shot ¦!shot.png|thumbnail!»",
            "«Sends DELETE item/¦{key}¦?all=true, '[old] note' stays at SITE=http://localhost:8080»\n\nlast",
            "h2. Top\n«Calls {{GET /item/¦{key}¦/note}} -in turn ¦{id}¦}}»\n----",
            "* a\n\n«With ¦{noformat}raw {code} text{noformat} ¦after»\n\n\nlast",
            "«Two  words (x) ¦{quote}lines\nof it{quote} ¦!a.png|width=9!\n¦{color:red}more{color}»",
            "«{key} ¦[~admin] did it ¦{code:java|borderStyle=solid}int a;{code}\n¦[b]»\n\n{panel}in{panel}",
        ] {
            let parts = sample.split { "«»".contains($0) }.map(String.init)
            let (above, line) = sample.hasPrefix("«") ? ("", parts[0]) : (parts[0], parts[1])
            let pieces = line.components(separatedBy: "¦")
            for end in ["\n", "\r\n"] {
                func markup(_ line: [String]) -> String {
                    (above + line.joined() + sample.split(separator: "»", omittingEmptySubsequences: false)[1])
                        .replacingOccurrences(of: "\n", with: end)
                }
                let wiki = markup(pieces)
                let base = try server(wiki)
                let first = try server(above).content!.count
                func wikiAfter(_ change: (inout [ADFNode]) -> Void) -> String? {
                    var (document, mentions) = (base, [String: String]())
                    change(&document.content!)
                    let text = document.editorMarkdown(mentions: &mentions)
                    let (after, lost) = base.editing(markdown: text, mentions: mentions)
                    XCTAssertFalse(lost, text)
                    return after.attr("wiki")
                }
                for i in pieces.indices {
                    let (before, after) = (Array(pieces[..<i]), Array(pieces[(i + 1)...]))
                    let gap = before.last?.hasSuffix("\n") == true ? "\n" : "\n\n"
                    if i > 0 {
                        XCTAssertEqual(
                            wikiAfter { $0.insert(p(text("New")), at: first + i) },
                            markup(before + [gap + "New\n\n", pieces[i]] + after))
                    }
                    let left =
                        after.isEmpty
                        ? [before.joined().trimmingCharacters(in: .whitespacesAndNewlines)] : before + [gap] + after
                    XCTAssertEqual(wikiAfter { $0.remove(at: first + i) }, markup(i == 0 ? after : left))
                }
            }
        }
        // A panel or a quote with its tags in the line too, and one block in the place of another.
        for (wiki, old, new, now) in [
            (
                "{panel:bgColor=#fff}in [a] {key} here {b}{panel}", "here", "here\n\nNew",
                "{panel:bgColor=#fff}in [a] {key} here \n\nNew\n\n{b}{panel}"
            ),
            (
                "{quote}in [a] {key} here\n\n_b_  {quote}", "here", "here\n>\n> New",
                "{quote}in [a] {key} here\n\nNew\n\n_b_  {quote}"
            ),
            ("a [b] {quote}c{quote} [d]", "> c", "New", "a [b] \n\nNew\n\n[d]"),
        ] {
            let (document, lost) = edited(try server(wiki), replacing(old, new))
            XCTAssertEqual(document.attr("wiki"), now)
            XCTAssertFalse(lost, wiki)
        }
    }

    /// The items and rows beside one that comes or goes stay as they were typed, over more lines than one too (CON-575).
    func testItemsAndRowsKeepTheirMarkup() throws {
        let list = ["* one [a]\nright under it", "\n* two {key} end", "\n** deep  (x)", "\n* three -b"]
        let table = ["||Name||Of [it]||", "\n|a\nb|two {key} end|", "\n|c|d  [e]|"]
        let new = ADFNode(type: "tableRow", content: [node("tableCell", nil, p(text("New")))])
        func without(_ n: ADFNode, _ path: [Int]) -> ADFNode {
            var n = n
            if path.count == 1 {
                n.content!.remove(at: path[0])
            } else {
                n.content![path[0]] = without(n.content![path[0]], Array(path.dropFirst()))
            }
            return n
        }
        func wikiAfter(_ wiki: String, _ change: (ADFNode) -> ADFNode) throws -> String? {
            var mentions: [String: String] = [:]
            let text = change(try server(wiki)).editorMarkdown(mentions: &mentions)
            let (after, lost) = try server(wiki).editing(markdown: text, mentions: mentions)
            XCTAssertFalse(lost, text)
            return after.attr("wiki")
        }
        XCTAssertEqual(
            try wikiAfter(list.joined()) { without($0, [0, 0]) }, list[1...].joined().trimmingCharacters(in: .newlines))
        XCTAssertEqual(try wikiAfter(list.joined()) { without($0, [0, 1, 3]) }, list[0] + list[1] + list[3])
        XCTAssertEqual(try wikiAfter(list.joined()) { without($0, [0, 2]) }, list[..<3].joined())
        XCTAssertEqual(try wikiAfter(table.joined()) { without($0, [0, 1]) }, table[0] + table[2])
        XCTAssertEqual(
            try wikiAfter(table.joined()) {
                var n = $0
                n.content![0].content!.insert(new, at: 2)
                return n
            }, table[0] + table[1] + "\n|New|" + table[2])
    }

    /// Where a block can stand in its line alone, the editor says so before it writes that anew (CON-575).
    func testMarkupThatCannotStayIsSaid() throws {
        let wiki = "*Kept*  as typed [a]\n\n{key} - no list [b]\n\n{quote}and -this-  too{quote}"
        for (old, new, lost) in [
            ("{key}\n\n", "{key}\n\nNew\n\n", true), ("{key}\n\n", "", true), ("no list", "not a list", false),
        ] {
            var session = EditSession(base: try server(wiki))
            var mentions: [String: String] = [:]
            let text = try replacing(old, new)(server(wiki).editorMarkdown(mentions: &mentions))
            let held = session.save(text, mentions: mentions, over: session.base)
            XCTAssertEqual(held == nil, lost, new)
            XCTAssertEqual(session.lossy, lost ? text : nil)
            // Told, the user can save it still, and no other line is touched.
            let edit = try XCTUnwrap(held ?? session.save(text, mentions: mentions, over: session.base))
            let after = try XCTUnwrap(edit.merged(into: server(wiki)).attr("wiki"))
            XCTAssertTrue(after.hasPrefix("*Kept*  as typed [a]\n\n"), after)
            XCTAssertTrue(after.hasSuffix("\n\n{quote}and -this-  too{quote}"), after)
        }
        // The same words, which somebody put in one line since.
        let base = try server("{key}\n\n\\- no list")
        let edit = DocumentEdit(base: base, edited: edited(base, replacing("{key}", "{key}\n\nNew")).document)
        XCTAssertEqual(try edit.merged(into: base).attr("wiki"), "{key}\n\nNew\n\n\\- no list")
        XCTAssertThrowsError(try edit.merged(into: server("{key} - no list"))) { XCTAssertTrue($0 is EditConflict) }
    }

    /// Markup that shows nothing is in no block: it stays where it is, like an empty line.
    func testMarkupThatShowsNothingStays() throws {
        let wiki = "one\n\n\\\\\n\ntwo\n\n{color:red}{color}\n\nthree"
        for (old, new) in [("three", "three\n\nfour"), ("two", "New\n\ntwo"), ("one", "once")] {
            XCTAssertEqual(
                edited(try server(wiki), replacing(old, new)).document.attr("wiki"),
                wiki.replacingOccurrences(of: old, with: new))
        }
    }

    /// An empty quote has no text an edit could be in.
    func testAnEmptyQuoteTakesText() throws {
        let (document, _) = edited(try server("one\n\n{quote}{quote}\n\n[two]")) {
            $0.replacingOccurrences(of: ">", with: "> New")
        }
        XCTAssertEqual(document.attr("wiki"), "one\n\n{quote}New{quote}\n\n[two]")
    }

    func testServerEditGoesIntoWhatJiraHasByNow() throws {
        let wiki = markup.joined(separator: "\r\n")
        let base = try server(wiki).namingMentions(["admin": "Jane Roe"])
        let edit = DocumentEdit(base: base, edited: edited(base, replacing("the gap", "the step")).document)
        let theirs = wiki.replacingOccurrences(of: "bgColor=#fff", with: "bgColor=#eee")
            .replacingOccurrences(of: "alpha", with: "omega")
        XCTAssertEqual(
            try edit.merged(into: server(theirs)).attr("wiki"),
            theirs.replacingOccurrences(of: "the gap", with: "the step"))
        XCTAssertThrowsError(
            try edit.merged(into: server(wiki.replacingOccurrences(of: "the gap", with: "a gap"))))
    }
}

// MARK: - Real documents

/// One letter of a text in a document, changed in both the document and the Markdown of it.
private struct Typo {
    let path: [Int]
    let at: Int
    let kind: Int
    let letter: Character

    static func all(in document: ADFNode) -> [[(path: [Int], at: Int)]] {
        var out: [[(path: [Int], at: Int)]] = []
        func visit(_ n: ADFNode, _ path: [Int]) {
            if let text = n.text.map(Array.init) {
                // An address that is its own text changes in two places.
                if n.marks?.contains(where: { $0.attrs?["href"] == n.text.map(JSONValue.string) }) == true { return }
                let spots = text.indices.filter { i in
                    i > 0 && i + 1 < text.count && text[i - 1...i + 1].allSatisfy(\.isLetter)
                }
                if !spots.isEmpty { out.append(spots.map { (path, $0) }) }
            } else if !n.type.hasPrefix("media") {
                for (i, child) in (n.content ?? []).enumerated() { visit(child, path + [i]) }
            }
        }
        visit(document, [])
        return out
    }

    private static func changing(_ n: ADFNode, _ path: ArraySlice<Int>, _ change: (String) -> String) -> ADFNode {
        var n = n
        if let i = path.first {
            n.content![i] = changing(n.content![i], path.dropFirst(), change)
        } else {
            n.text = change(n.text!)
        }
        return n
    }

    private func mistyped(_ s: String, at i: Int) -> String {
        var c = Array(s)
        switch kind {
        case 0: c[i] = c[i] == letter ? "ñ" : letter
        case 1: c.insert(letter, at: i)
        default: c.remove(at: i)
        }
        return String(c)
    }

    func document(_ n: ADFNode) -> ADFNode { Self.changing(n, path[...]) { mistyped($0, at: at) } }

    /// The Markdown with the typo in it: a mark put in the document shows where.
    func markdown(_ n: ADFNode, _ mentions: inout [String: String]) -> String? {
        let plain = n.editorMarkdown(mentions: &mentions)
        let marked = Self.changing(n, path[...]) {
            var c = Array($0)
            c.insert("\u{E000}", at: at)
            return String(c)
        }.editorMarkdown(mentions: &mentions)
        guard let i = Array(marked).firstIndex(of: "\u{E000}"), marked.filter({ $0 != "\u{E000}" }) == plain else {
            return nil
        }
        return mistyped(plain, at: i)
    }
}

/// Typos put into real documents, and the same with Jira between. Skipped unless the environment names a folder of them,
/// one JSON file each, with its "adf" or "wiki": TEST_RUNNER_CONDUCTOR_CORPUS (xcodebuild strips the prefix). The live
/// test takes _SITE / _EMAIL / _TOKEN or _SERVER_SITE / _SERVER_TOKEN beside it and writes to scratch issues in QA.
final class CorpusTests: XCTestCase {
    private func corpus() throws -> [(name: String, document: ADFNode)] {
        guard let folder = ProcessInfo.processInfo.environment["CONDUCTOR_CORPUS"] else {
            throw XCTSkip("No documents in the environment")
        }
        return try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".json") }.sorted().map
        {
            struct File: Decodable { let adf, wiki: ADFNode? }
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: URL(filePath: folder + "/" + $0)))
            return ($0, try XCTUnwrap(file.adf ?? file.wiki, $0))
        }
    }

    private func typos(_ document: ADFNode, _ count: Int, _ random: inout some RandomNumberGenerator) -> [Typo] {
        let texts = Typo.all(in: document)
        guard !texts.isEmpty else { return [] }
        return (0..<count).map { n in
            let (path, at) = texts.randomElement(using: &random)!.randomElement(using: &random)!
            return Typo(
                path: path, at: at, kind: n % 3, letter: "abcdefghijklmnopqrstuvwxyz".randomElement(using: &random)!)
        }
    }

    /// The same numbers every run.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private func linesApart(_ a: String, _ b: String) -> Int {
        let (a, b) = (a.components(separatedBy: "\n"), b.components(separatedBy: "\n"))
        return a.count == b.count ? zip(a, b).filter { $0 != $1 }.count : max(a.count, b.count)
    }

    func testATypoChangesNothingElse() throws {
        var (documents, edits, unrelated) = (0, 0, 0)
        for (n, (name, document)) in try corpus().enumerated() {
            documents += 1
            var dice = Dice(state: UInt64(n))
            for typo in typos(document, 3, &dice) {
                var mentions: [String: String] = [:]
                guard let markdown = typo.markdown(document, &mentions) else { continue }
                edits += 1
                let (after, _) = document.editing(markdown: markdown, mentions: mentions)
                let right =
                    document.attr("wiki").map { linesApart($0, after.attr("wiki")!) == 1 }
                    ?? (after == typo.document(document))
                if !right {
                    unrelated += 1
                    print("unrelated change: \(name), typo \(typo.kind) at \(typo.path)")
                }
            }
        }
        print("\(documents) documents, \(edits) edits, \(unrelated) with unrelated changes")
        XCTAssertEqual(unrelated, 0)
    }

    /// Jira makes the pictures and files of this one itself, from markup sent to its older API: a new issue takes no
    /// document that names any.
    func testFilesStayThroughAnEdit() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite), let email = env["CONDUCTOR_EMAIL"],
            let token = env["CONDUCTOR_TOKEN"], env["CONDUCTOR_CORPUS"] != nil
        else { throw XCTSkip("No live credentials in the environment") }
        let c = JiraClient(account: Account(site: site, email: email, token: token))
        let types = try await c.createIssueTypes(project: "QA")
        let type = try XCTUnwrap(types.first { $0.name == "Task" })
        let created = try await c.createIssue(fields: [
            "project": .object(["key": .string("QA")]), "issuetype": .object(["id": .string(type.id)]),
            "summary": .string("CON-527 scratch files"),
        ])
        try requireQA([created.key])
        addTeardownBlock { try await c.deleteIssue(key: created.key) }
        let dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        _ = try await c.uploadAttachment(created.key, data: Data(base64Encoded: dot)!, filename: "dot.png")
        _ = try await c.uploadAttachment(created.key, data: Data("{}".utf8), filename: "data.json")
        var request = URLRequest(url: site.appending(path: "rest/api/2/issue/\(created.key)"))
        request.httpMethod = "PUT"
        request.setValue(
            "Basic " + Data("\(email):\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let wiki = "Some words\n\n!dot.png|width=50!\n\nMore of them [^data.json] here\n\n{panel}In a panel{panel}"
        request.httpBody = try JSONEncoder().encode(["fields": ["description": wiki]])
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
        let before = try await c.issue(created.key)
        let base = try XCTUnwrap(before.fields.description)
        XCTAssertNotEqual(base, base.withoutFiles, "no file in it")
        var mentions: [String: String] = [:]
        let markdown = base.editorMarkdown(mentions: &mentions)
        for (old, new) in [("words", "word"), ("here", "hear"), ("In a", "On a")] {
            let now = try await c.issue(created.key)
            let text = markdown.replacingOccurrences(of: old, with: new)
            let edit = DocumentEdit(base: base, edited: base.editing(markdown: text, mentions: mentions).document)
            try await c.editDescription(created.key, edit)
            let after = try await c.issue(created.key)
            func changing(_ n: ADFNode) -> ADFNode {
                var n = n
                n.text = n.text?.replacingOccurrences(of: old, with: new)
                n.content = n.content?.map(changing)
                return n
            }
            // Each edit is of the first text, so it goes into the others by now.
            XCTAssertEqual(after.fields.description, now.fields.description.map(changing), old)
        }
    }

    func testJiraStoresTheEditAndKeepsTheRest() async throws {
        let env = ProcessInfo.processInfo.environment
        let server = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite)
        guard let site = server ?? env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite),
            let token = env[server == nil ? "CONDUCTOR_TOKEN" : "CONDUCTOR_SERVER_TOKEN"]
        else { throw XCTSkip("No live credentials in the environment") }
        let c = JiraClient(
            account: Account(site: site, email: server == nil ? env["CONDUCTOR_EMAIL"] ?? "" : "", token: token))
        // The documents with the most kinds of content, each bringing one the others lack as long as there are such.
        func kinds(_ n: ADFNode) -> Set<String> {
            (n.content ?? []).reduce(Set((n.marks ?? []).map(\.type)).union([n.type])) { $0.union(kinds($1)) }
        }
        var left = try corpus().filter { $0.document.withoutFiles == $0.document || server != nil }
            .filter { $0.document.plainText.count < 20_000 }.map { ($0.name, $0.document, kinds($0.document)) }
        var seen = Set<String>()
        var chosen: [(String, ADFNode)] = []
        while chosen.count < 20,
            let best = left.indices.max(by: {
                (left[$0].2.subtracting(seen).count, left[$0].2.count) < (
                    left[$1].2.subtracting(seen).count, left[$1].2.count
                )
            })
        {
            let (name, document, kinds) = left.remove(at: best)
            seen.formUnion(kinds)
            chosen.append((name, document))
        }
        let types = try await c.createIssueTypes(project: "QA")
        let type = try XCTUnwrap(types.first { $0.name == "Task" } ?? types.first { !$0.isSubtask })
        var (stored, edits) = (0, 0)
        for (n, (name, document)) in chosen.enumerated() {
            let created = try await c.createIssue(fields: [
                "project": .object(["key": .string("QA")]), "issuetype": .object(["id": .string(type.id)]),
                "summary": .string("CON-527 scratch \(n)"), "description": try JSONValue(document),
            ])
            try requireQA([created.key])
            addTeardownBlock { try await c.deleteIssue(key: created.key) }
            try await c.addComment(created.key, body: document)
            let before = try await c.issue(created.key)
            let description = try XCTUnwrap(before.fields.description, name)
            let comment = try XCTUnwrap(before.fields.comment?.comments.first, name)
            stored += 1
            var dice = Dice(state: UInt64(n + 1))
            guard let typo = typos(description, 1, &dice).first else { continue }
            var mentions: [String: String] = [:]
            let markdown = try XCTUnwrap(typo.markdown(description, &mentions), name)
            let edit = DocumentEdit(
                base: description, edited: description.editing(markdown: markdown, mentions: mentions).document)
            try await c.editDescription(created.key, edit)
            try await c.updateComment(
                created.key, id: comment.id,
                DocumentEdit(
                    base: comment.body, edited: comment.body.editing(markdown: markdown, mentions: mentions).document))
            let after = try await c.issue(created.key)
            for (old, new) in [
                (description, after.fields.description), (comment.body, after.fields.comment?.comments.first?.body),
            ] {
                let new = try XCTUnwrap(new, name)
                if let wiki = old.attr("wiki") {
                    XCTAssertEqual(linesApart(wiki, new.attr("wiki")!), 1, name)
                } else {
                    XCTAssertEqual(new, typo.document(old), name)
                }
                edits += 1
            }
        }
        print("\(stored) documents stored, \(edits) edits read back; kinds: \(seen.sorted().joined(separator: ", "))")
    }
}
