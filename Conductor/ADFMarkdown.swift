import Foundation

// Minimal Markdown ⇄ Atlassian Document Format, enough for comments and descriptions
// written by hand: headings, lists (nested), quotes, fenced code, rules, pipe tables, bold/italic/code/strike,
// links, bare URLs and @mentions. Anything fancier survives a read but not an edit round-trip.
// A backslash is an escape only before what would be read as markup without it, so C:\*.txt stays as typed.

extension ADFNode {
    /// Markdown → ADF. `mentions` maps a display name to an accountId; "@Name" in the text becomes a mention node.
    static func document(markdown: String, mentions: [String: String] = [:]) -> ADFNode {
        var markdown = markdown
        markdown.makeContiguousUTF8()
        let lines = markdown.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        return ADFNode(type: "doc", version: 1, content: blocks(lines, mentions: mentions))
    }

    /// The blocks in `lines`. `parent` takes no others than ADF allows in it; the rest stays text.
    private static func blocks(
        _ lines: [Substring], in parent: String = "doc", mentions: [String: String]
    ) -> [ADFNode] {
        var blocks: [ADFNode] = []
        var paragraph: [Substring] = []
        var i = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(ADFNode(type: "paragraph", content: joinedInline(paragraph, mentions: mentions)))
            paragraph = []
        }

        while i < lines.count {
            let next = i + 1 < lines.count ? lines[i + 1] : nil
            var start = start(of: lines[i], next: next)
            switch start {
            case .heading, .rule, .quote: if parent == "blockquote" { start = nil }
            case .table: if parent != "doc" { start = nil }
            case .item(let marker): if parent == "blockquote", marker.done != nil { start = nil }
            default: break
            }
            guard let start else {
                let line = trimmed(lines[i])
                if line.isEmpty {
                    flush()
                } else {
                    paragraph.append(unguarded(line, next: next, first: paragraph.isEmpty))
                }
                i += 1
                continue
            }
            flush()
            switch start {
            case .fence(let ticks, let language):
                let code = code(lines, at: i, ticks: ticks, language: language, indent: indent(of: lines[i]))
                blocks.append(code.node)
                if !code.after.isEmpty { paragraph = [code.after] }
                i = code.next
            case .rule:
                blocks.append(ADFNode(type: "rule"))
                i += 1
            case .heading(let level, let text):
                blocks.append(
                    ADFNode(
                        type: "heading", attrs: ["level": .number(Double(level))],
                        content: inlineNodes(text, mentions: mentions)))
                i += 1
            case .quote:
                var quote: [Substring] = []
                while i < lines.count, case let t = trimmed(lines[i]), t.utf8.first == UInt8(ascii: ">") {
                    let inner = t.dropFirst()
                    quote.append(inner.utf8.first.map(isBlank) == true ? inner.dropFirst() : inner)
                    i += 1
                }
                let inner = Self.blocks(quote, in: "blockquote", mentions: mentions)
                blocks.append(
                    ADFNode(
                        type: "blockquote", content: inner.isEmpty ? [ADFNode(type: "paragraph", content: [])] : inner))
            case .table:
                var rows: [ADFNode] = []
                let columns = cells(lines[i]).count
                let first = i
                while i < lines.count, trimmed(lines[i]).utf8.first == UInt8(ascii: "|") {
                    defer { i += 1 }
                    if i == first + 1 { continue }  // the rule line
                    var texts = cells(lines[i])
                    // A pipe typed in code splits its cell only where the row has room for one more.
                    if texts.count > columns { texts = cells(lines[i], keepingCode: true) }
                    rows.append(
                        ADFNode(
                            type: "tableRow",
                            content: texts.map {
                                ADFNode(
                                    type: i == first ? "tableHeader" : "tableCell",
                                    content: cell($0, mentions: mentions))
                            }))
                }
                blocks.append(
                    ADFNode(
                        type: "table", attrs: ["isNumberColumnEnabled": .bool(false), "layout": .string("default")],
                        content: rows))
            case .item(let marker):
                let (node, next) = list(lines, from: i, marker, parent: -1, mentions: mentions)
                blocks.append(node)
                i = next
            }
        }
        flush()
        return blocks
    }

    private struct Marker {
        var indent: Int
        /// A bullet, a number, or a task ("- [ ]" open, "- [x]" done: `done` is nil for the other two).
        var order: Int?
        var done: Bool?
        var text: Substring
    }

    /// What a line starts when it is no paragraph's text.
    private enum Start {
        case fence(Int, Substring)
        case rule
        case heading(Int, Substring)
        case quote, table
        case item(Marker)
    }

    private static func isBlank(_ b: UInt8) -> Bool { b == 32 || b == 9 }
    private static func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }

    private static func trimmed(_ s: Substring) -> Substring {
        let bytes = s.utf8
        guard let first = bytes.firstIndex(where: { !isBlank($0) }) else { return s.suffix(0) }
        return s[first...bytes.lastIndex { !isBlank($0) }!]
    }

    private static func indent(of line: Substring) -> Int { line.utf8.prefix(while: isBlank).count }

    private static func start(of line: Substring, next: Substring?) -> Start? {
        let t = line[(line.utf8.firstIndex { !isBlank($0) } ?? line.endIndex)...]
        guard let first = t.utf8.first else { return nil }
        switch first {
        case UInt8(ascii: "`"):
            let ticks = t.utf8.prefix { $0 == first }.count
            let language = trimmed(t.dropFirst(ticks))
            return ticks < 3 || language.utf8.contains(first) ? nil : .fence(ticks, language)
        case UInt8(ascii: "#"):
            let level = t.utf8.prefix { $0 == first }.count
            let rest = t.dropFirst(level)
            return level > 6 || rest.utf8.first.map(isBlank) != true ? nil : .heading(level, trimmed(rest))
        case UInt8(ascii: ">"):
            // ">=1.2 <2" is a version.
            return t.utf8.dropFirst().first.map { $0 == UInt8(ascii: "=") || isDigit($0) } == true ? nil : .quote
        case UInt8(ascii: "|"):
            // A pipe table: a header row, a |---| rule, then rows. The one block the editor shows that way.
            guard let next, case let rule = trimmed(next), rule.utf8.first == first,
                rule.utf8.allSatisfy({ isBlank($0) || "|:-".utf8.contains($0) }),
                rule.wholeMatch(of: /\|(\s*:?-+:?\s*\|)+/) != nil
            else { return nil }
            return .table
        case UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            if t.utf8.count < 20, case let s = trimmed(t), s == "---" || s == "***" { return .rule }
            return marker(t, indent: indent(of: line)).map { .item($0) }
        default: return nil
        }
    }

    /// The list marker `t` starts with. It needs a blank after it: "- " is an empty item, "-" is text.
    private static func marker(_ t: Substring, indent: Int) -> Marker? {
        let digits = t.utf8.prefix { isDigit($0) }.count
        let rest = t.dropFirst(digits + 1)
        guard rest.utf8.first.map(isBlank) == true else { return nil }
        if digits > 0 {
            guard let n = Int(t.prefix(digits)), n <= 1_000_000_000, ".)".contains(t.dropFirst(digits).first!) else {
                return nil
            }
            return Marker(indent: indent, order: n, text: trimmed(rest))
        }
        let text = rest.drop { $0 == " " || $0 == "\t" }
        if isBox(text) {
            return Marker(indent: indent, done: text.dropFirst().first != " ", text: trimmed(text.dropFirst(3)))
        }
        // "* */4 * * *" is a schedule.
        if t.utf8.first == UInt8(ascii: "*"),
            text.prefixMatch(of: /(?=[^*]*\*)([\dA-Z*\/,\-]+[ \t]+){3}[\dA-Z*\/,\-]+(?:\s|$)/) != nil
        {
            return nil
        }
        return Marker(indent: indent, text: trimmed(text))
    }

    /// A task's box, with the blank after it.
    private static func isBox(_ s: some StringProtocol) -> Bool {
        let b = Array(s.utf8.prefix(4))
        return b.count == 4 && b[0] == UInt8(ascii: "[") && " xX".utf8.contains(b[1]) && b[2] == UInt8(ascii: "]")
            && isBlank(b[3])
    }

    /// Where a backslash keeps a line from starting a block: before its first character, or after a list number.
    private static func guardPoint(_ line: Substring) -> (at: Substring.Index, bare: Substring) {
        let at = line.utf8.firstIndex { !isDigit($0) } ?? line.endIndex
        let rest = line[at...].drop { $0 == "\\" }
        return (at, rest.startIndex == at ? line : Substring(line[..<at] + rest))
    }

    /// Whether `line` without its backslashes starts a block. In an item's first line only a fence or a box does.
    private static func needsGuard(_ bare: Substring, next: Substring?, item: Marker?) -> Bool {
        guard let item else { return start(of: bare, next: next) != nil }
        if case .fence = start(of: bare, next: nil) { return true }
        return item.order == nil && item.done == nil && isBox(bare)
    }

    /// A paragraph's line as its text: less the backslash that kept it from starting a block. A backslash alone is an
    /// empty line in a paragraph.
    private static func unguarded(
        _ line: Substring, next: Substring?, first: Bool, item: Marker? = nil
    ) -> Substring {
        guard line.utf8.contains(UInt8(ascii: "\\")) else { return line }
        if !first, line.allSatisfy({ $0 == "\\" }) { return line.dropFirst() }
        let (at, bare) = guardPoint(line)
        guard bare.utf8.count < line.utf8.count, needsGuard(bare, next: next, item: item) else { return line }
        return Substring(line[..<at] + line[at...].dropFirst())
    }

    private static func guarded(_ lines: [String], item: Marker? = nil) -> [String] {
        lines.enumerated().map { n, line in
            if n > 0, line.allSatisfy({ $0 == "\\" }) { return "\\" + line }
            let (at, bare) = guardPoint(line[...])
            let next = n + 1 < lines.count ? lines[n + 1][...] : nil
            return needsGuard(bare, next: next, item: n == 0 ? item : nil) ? line[..<at] + "\\" + line[at...] : line
        }
    }

    /// The code block whose fence opens at `i`, the line after it, and any text typed on the closing fence's line, which
    /// starts the next paragraph: it went with the fence (CON-341).
    private static func code(
        _ lines: [Substring], at i: Int, ticks: Int, language: Substring, indent: Int
    ) -> (node: ADFNode, after: Substring, next: Int) {
        let fence = String(repeating: "`", count: ticks)
        let end = lines[(i + 1)...].firstIndex { trimmed($0).hasPrefix(fence) } ?? lines.count
        let code = lines[(i + 1)..<end].map { $0.dropFirst(min(indent, Self.indent(of: $0))) }
        return (
            ADFNode(
                type: "codeBlock",
                attrs: language.isEmpty ? nil : ["language": .string(String(language))],
                // An empty block is written with an empty line, and ADF has no empty text.
                content: code.isEmpty || code == [""]
                    ? [] : [ADFNode(type: "text", text: code.joined(separator: "\n"))]),
            end < lines.count ? trimmed(trimmed(lines[end]).drop { $0 == "`" }) : "", end + 1
        )
    }

    /// The texts of a table row's cells: "\|" is a pipe of the cell's own, <br> a line's end and "\<br>" its text.
    private static func cells(_ line: Substring, keepingCode: Bool = false) -> [String] {
        let row = Array(trimmed(line).dropFirst())
        let code = keepingCode ? MarkdownLine.codeEnds(row) : [:]
        var cells = [""]
        var i = 0
        while i < row.count {
            let escaped = row[i] == "\\" && i + 1 < row.count
            if let end = code[i] {
                cells[cells.count - 1] += String(row[i..<end]).replacing("\\|", with: "|")
                i = end
            } else if escaped, row[i + 1] == "|" {
                cells[cells.count - 1].append("|")
                i += 2
            } else if row[i] == MarkdownLine.joiner, i > 0, row[i - 1] == "\\", lineBreak(row, at: i + 1) != nil {
                i += 1  // It keeps a backslash at a line's end from the break after it.
            } else if let n = lineBreak(row, at: escaped ? i + 1 : i) {
                cells[cells.count - 1] += escaped ? String(row[(i + 1)..<(i + 1 + n)]) : "\n"
                i += escaped ? n + 1 : n
            } else {
                if row[i] == "|" { cells.append("") } else { cells[cells.count - 1].append(row[i]) }
                i += 1
            }
        }
        if cells.count > 1, cells.last!.isEmpty, row.last == "|" { cells.removeLast() }
        return cells.map { String(trimmed($0[...])) }
    }

    /// The length of the <br>, <br/> or <br /> at `i`.
    private static func lineBreak(_ s: [Character], at i: Int) -> Int? {
        guard i + 3 < s.count, s[i] == "<", s[i + 1] == "b", s[i + 2] == "r" else { return nil }
        return ["<br>", "<br/>", "<br />"].first { s[i...].starts(with: $0) }?.count
    }

    /// A cell of one line is a paragraph, whatever it starts with. One with breaks holds blocks.
    private static func cell(_ text: String, mentions: [String: String]) -> [ADFNode] {
        guard text.contains("\n") else {
            return [ADFNode(type: "paragraph", content: inlineNodes(text[...], mentions: mentions))]
        }
        let inner = blocks(
            text.split(separator: "\n", omittingEmptySubsequences: false), in: "cell", mentions: mentions)
        return inner.isEmpty ? [ADFNode(type: "paragraph", content: [])] : inner
    }

    private static func joinedInline(_ lines: [Substring], mentions: [String: String]) -> [ADFNode] {
        var out: [ADFNode] = []
        for (n, line) in lines.enumerated() {
            if n > 0 { out.append(ADFNode(type: "hardBreak")) }
            out += inlineNodes(line, mentions: mentions)
        }
        return out
    }

    /// Consecutive items of one kind, each with the deeper text, code and lists under it. A task holds inline text only
    /// (ADF allows nothing else): a task list under it goes into its list, any other starts one of its own.
    private static func list(
        _ lines: [Substring], from start: Int, _ first: Marker, parent: Int, mentions: [String: String]
    ) -> (ADFNode, Int) {
        let task = first.done != nil
        var items: [ADFNode] = []
        var i = start
        var level = first.indent
        while i < lines.count, case .item(let marker) = Self.start(of: lines[i], next: nil),
            (marker.order != nil) == (first.order != nil), (marker.done != nil) == task, marker.indent > parent,
            marker.indent <= level
        {
            level = marker.indent
            var content: [ADFNode] = []
            var nested: [ADFNode] = []
            var paragraph: [Substring] = []
            func flush() {
                guard !paragraph.isEmpty else { return }
                content.append(ADFNode(type: "paragraph", content: joinedInline(paragraph, mentions: mentions)))
                paragraph = []
            }
            func addCode(at line: Int, _ ticks: Int, _ language: Substring, indent: Int) {
                let code = code(lines, at: line, ticks: ticks, language: language, indent: indent)
                flush()
                content.append(code.node)
                if !code.after.isEmpty { paragraph = [code.after] }
                i = code.next
            }
            if !task, case .fence(let ticks, let language) = Self.start(of: marker.text, next: nil) {
                addCode(at: i, ticks, language, indent: level + 2)
            } else {
                paragraph = [unguarded(marker.text, next: nil, first: true, item: marker)]
                i += 1
            }
            inside: while let next = lines[i...].firstIndex(where: { !$0.utf8.allSatisfy(isBlank) }) {
                // After a blank line only text as deep as the item's own is still the item's.
                let depth = indent(of: lines[next])
                guard depth >= level + (next > i ? 2 : 1) else { break }
                let after = next + 1 < lines.count ? lines[next + 1] : nil
                switch Self.start(of: lines[next], next: after) {
                case .item(let inner):
                    if task, inner.done == nil { break inside }
                    if !task { flush() }
                    let (child, end) = list(lines, from: next, inner, parent: level, mentions: mentions)
                    if task { nested.append(child) } else { content.append(child) }
                    i = end
                case .fence(let ticks, let language):
                    if task { break inside }
                    addCode(at: next, ticks, language, indent: depth)
                case .some: break inside  // ADF allows no quote, heading, rule or table in an item.
                case nil:
                    if !nested.isEmpty { break inside }
                    // A blank line parts two paragraphs, and is a line of its own in a task.
                    if task { paragraph += Array(repeating: "", count: next - i) } else if next > i { flush() }
                    paragraph.append(unguarded(trimmed(lines[next]), next: after, first: paragraph.isEmpty))
                    i = next + 1
                }
            }
            if task {
                items.append(
                    ADFNode(
                        type: "taskItem",
                        attrs: [
                            "localId": .string(UUID().uuidString), "state": .string(marker.done! ? "DONE" : "TODO"),
                        ],
                        content: joinedInline(paragraph, mentions: mentions)))
                items += nested
            } else {
                flush()
                items.append(ADFNode(type: "listItem", content: content))
            }
        }
        if task {
            return (ADFNode(type: "taskList", attrs: ["localId": .string(UUID().uuidString)], content: items), i)
        }
        guard let order = first.order else { return (ADFNode(type: "bulletList", content: items), i) }
        let attrs: [String: JSONValue]? = order == 1 ? nil : ["order": .number(Double(order))]
        return (ADFNode(type: "orderedList", attrs: attrs, content: items), i)
    }

    /// The marks Markdown keeps, in the order Jira's own editor puts them.
    fileprivate static let writtenMarks = ["link", "em", "strong", "strike", "code"]

    /// One line of inline Markdown into text/mention nodes.
    static func inlineNodes(_ text: Substring, mentions: [String: String]) -> [ADFNode] {
        MarkdownLine.isPlain(text)
            ? (text.isEmpty ? [] : [ADFNode(type: "text", text: String(text))])
            : MarkdownLine(Array(text), mentions: mentions).nodes
    }

    // MARK: ADF → Markdown

    /// Markdown for editing. Mentions found on the way are recorded so they survive the trip back.
    func markdown(mentions: inout [String: String]) -> String {
        (content ?? []).map { $0.blockMarkdown(indent: "", mentions: &mentions) }.joined(separator: "\n\n")
    }

    /// Node types the Markdown round-trip would flatten or drop. Cards, statuses and dates go out as their text and
    /// come back as plain text; so does a custom emoji, which has only a short name (a standard one is its character).
    /// Block and embed cards and extensions go out as nothing, and so does every mark but the five the writer puts
    /// out: underline, colour, sub- and superscript, a highlight, a paragraph's alignment or indent.
    var hasLossyNodes: Bool {
        let lossy: Set<String> = [
            "media", "mediaSingle", "mediaGroup", "mediaInline", "panel", "expand", "nestedExpand", "layoutSection",
            "decisionList", "inlineCard", "status", "date", "blockCard", "embedCard", "extension", "inlineExtension",
            "bodiedExtension", "multiBodiedExtension", "placeholder",
        ]
        if lossy.contains(type) || (type == "emoji" && attr("text") == nil) { return true }
        if (marks ?? []).contains(where: { !Self.writtenMarks.contains($0.type) }) { return true }
        return (content ?? []).contains { $0.hasLossyNodes }
    }

    private func blockMarkdown(indent: String, mentions: inout [String: String]) -> String {
        let inner = indent + "  "
        switch type {
        case "paragraph":
            return Self.guarded(textLines(&mentions)).map { indent + $0 }.joined(separator: "\n")
        case "heading":
            let level = attrs?["level"]?.int ?? 1
            return indent + String(repeating: "#", count: max(1, min(6, level))) + " "
                + textLines(&mentions).joined(separator: " ")
        case "bulletList", "orderedList":
            let start = type == "orderedList" ? attrs?["order"]?.int ?? 1 : nil
            return (content ?? []).enumerated().map { i, item in
                let marker = Marker(indent: 0, order: start.map { $0 + i }, text: "")
                var text = indent + (marker.order.map { "\($0). " } ?? "- ")
                var rest = (item.content ?? [])[...]
                var last = "paragraph"
                if let first = rest.first, first.type == "paragraph" {
                    text += Self.guarded(first.textLines(&mentions), item: marker).joined(separator: "\n" + inner)
                    rest.removeFirst()
                } else if let first = rest.first, first.type == "codeBlock" {
                    text += first.blockMarkdown(indent: inner, mentions: &mentions).dropFirst(inner.count)
                    last = first.type
                    rest.removeFirst()
                }
                for child in rest {
                    let part = child.blockMarkdown(indent: inner, mentions: &mentions)
                    guard part.contains(where: { !$0.isWhitespace }) else { continue }
                    // A blank line keeps two paragraphs, or two lists of a kind, from reading as one, and text after a
                    // list from reading as its last item's.
                    text += (child.type == last || child.type == "paragraph" ? "\n\n" : "\n") + part
                    last = child.type
                }
                return text
            }.joined(separator: "\n")
        case "taskList":
            return (content ?? []).map {
                if $0.type == "taskList" { return $0.blockMarkdown(indent: inner, mentions: &mentions) }
                let done = $0.attr("state") == "DONE"
                return indent + (done ? "- [x] " : "- [ ] ")
                    + Self.guarded($0.textLines(&mentions), item: Marker(indent: 0, done: done, text: ""))
                    .joined(separator: "\n" + inner)
            }.joined(separator: "\n")
        case "codeBlock":
            let code = (content ?? []).map(\.plainText).joined()
            let fence = String(repeating: "`", count: max(3, MarkdownLine.longestTicks(code) + 1))
            return indent + fence + (attr("language") ?? "") + "\n" + indent
                + code.replacing("\n", with: "\n" + indent) + "\n" + indent + fence
        case "blockquote":
            // ADF has no heading in a quote, and the reader takes none there: Server's goes out as its text.
            return (content ?? []).map {
                var block = $0
                if block.type == "heading" { block.type = "paragraph" }
                return block.blockMarkdown(indent: "", mentions: &mentions)
            }.joined(separator: "\n\n").split(separator: "\n", omittingEmptySubsequences: false)
                .map { indent + ($0.isEmpty ? ">" : "> " + $0) }.joined(separator: "\n")
        case "rule":
            return indent + "---"
        case "table":
            var rows: [String] = []
            for (r, row) in (content ?? []).enumerated() {
                let cells = (row.content ?? []).map { $0.cellMarkdown(&mentions) }
                rows.append(indent + "| " + cells.joined(separator: " | ") + " |")
                if r == 0 { rows.append(indent + "|" + cells.map { _ in " --- |" }.joined()) }
            }
            return rows.joined(separator: "\n")
        case "mediaSingle", "mediaGroup":
            return indent + (content ?? []).map { "(image: \($0.attr("alt") ?? "attachment"))" }.joined(separator: " ")
        default:
            if let content, !content.isEmpty, content.first?.type != "text" {
                return content.map { $0.blockMarkdown(indent: indent, mentions: &mentions) }.joined(separator: "\n\n")
            }
            return Self.guarded(textLines(&mentions)).map { indent + $0 }.joined(separator: "\n")
        }
    }

    /// A cell on one line, its breaks as <br>. One that ends with <br> holds a single block that is no paragraph.
    private func cellMarkdown(_ mentions: inout [String: String]) -> String {
        let blocks = content ?? []
        var text: String
        if blocks.count == 1, blocks[0].type == "paragraph", case let lines = blocks[0].textLines(&mentions),
            lines.count == 1
        {
            text = lines[0]
        } else {
            text = blocks.map { $0.blockMarkdown(indent: "", mentions: &mentions) }.joined(separator: "\n\n")
            if blocks.count == 1, blocks[0].type != "paragraph", !text.contains("\n"), !text.isEmpty { text += "\n" }
        }
        if text.contains("<br") { text = text.replacing(/<br ?\/?>/) { "\\" + $0.0 } }
        return text.replacing("|", with: "\\|").replacing("\\\n", with: "\\\(MarkdownLine.joiner)\n")
            .replacing("\n", with: "<br>")
    }

    /// The inline content line by line, as Markdown that reads back the same. Blanks at a line's ends are not read, nor
    /// are empty lines at the start and end.
    private func textLines(_ mentions: inout [String: String]) -> [String] {
        var lines: [[MarkdownLine.Part]] = [[]]
        for n in content ?? [] { n.addParts(to: &lines, mentions: &mentions) }
        var out = lines.map { String(Self.trimmed(MarkdownLine.markdown($0, mentions: mentions)[...])) }
        while out.count > 1, out.last!.isEmpty { out.removeLast() }
        while out.count > 1, out[0].isEmpty { out.removeFirst() }
        return out
    }

    private func addParts(to lines: inout [[MarkdownLine.Part]], mentions: inout [String: String]) {
        var part = MarkdownLine.Part(text: "")
        switch type {
        case "text":
            part.text = text ?? ""
            let kept = (marks ?? []).filter { Self.writtenMarks.contains($0.type) }
            part.href = kept.first { $0.type == "link" }?.attrs?["href"]?.string
            part.marks = Set(kept.map(\.type).filter { $0 != "link" })
        case "hardBreak": part.text = "\n"
        case "mention":
            let text = attr("text") ?? "@someone"
            let name = text.hasPrefix("@") ? String(text.dropFirst()) : text
            part.text = "@" + name
            if let id = attr("id") {
                mentions[name] = id
                part.mention = id
            }
        case "inlineCard":
            part.text = attr("url") ?? ""
            part.href = part.text
        case "date":
            if let ms = attrs?["timestamp"]?.string.flatMap(Double.init) {
                part.text = Date(timeIntervalSince1970: ms / 1000).formatted(date: .abbreviated, time: .omitted)
            }
        case "emoji": part.text = attr("text") ?? attr("shortName") ?? ""
        case "status": part.text = attr("text") ?? ""
        default: for n in content ?? [] { n.addParts(to: &lines, mentions: &mentions) }
        }
        for (i, text) in part.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { lines.append([]) }
            part.text = String(text)
            if !text.isEmpty { lines[lines.count - 1].append(part) }
        }
    }
}

/// One line of inline Markdown, read from left to right as CommonMark reads it, but stricter about the signs that
/// formulas, schedules, file patterns and identifiers hold: a mark never opens or closes beside a space, "*" and "_"
/// not inside a word, and "**" not between two operands.
struct MarkdownLine {
    /// Text and its marks. A mention's text is "@" and the name.
    struct Part: Equatable {
        var text: String
        var marks: Set<String> = []
        var href: String?
        var mention: String?

        var node: ADFNode {
            if let mention {
                return ADFNode(type: "mention", attrs: ["id": .string(mention), "text": .string(text)])
            }
            let all = ADFNode.writtenMarks.filter { $0 == "link" ? href != nil : marks.contains($0) }
                .map { ADFMark(type: $0, attrs: $0 == "link" ? ["href": .string(href!)] : nil) }
            return ADFNode(type: "text", text: text, marks: all.isEmpty ? nil : all)
        }

        /// Jira refuses a code span with any mark but a link, and a mention takes none.
        var isAtom: Bool { mention != nil || marks.contains("code") }
    }

    /// A mark as it stands in the line: where its opening and its closing signs are.
    struct Span {
        var mark: String
        var open: Range<Int>
        var close: Range<Int>
        var outer: Range<Int> { open.lowerBound..<close.upperBound }
        var inner: Range<Int> { open.upperBound..<close.lowerBound }
    }

    private(set) var parts: [Part] = []
    private(set) var spans: [Span] = []
    var nodes: [ADFNode] { parts.map(\.node) }

    /// U+2060, a character without a width. The writer puts it outside a sign that the rules above would leave as text
    /// ("a*b*c" with the b in italics), and after an escaped sign that no rule would take for markup.
    static let joiner: Character = "\u{2060}"

    /// Whether `text` holds nothing that could be markup.
    static func isPlain(_ text: Substring) -> Bool {
        var last: UInt8 = 0
        for b in text.utf8 {
            switch b {
            case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: "["),
                UInt8(ascii: "@"):
                return false
            case UInt8(ascii: "/"): if last == UInt8(ascii: ":") { return false }
            default: break
            }
            last = b
        }
        return true
    }

    // MARK: Reading

    private enum Piece {
        case part(Part)
        case run(Int)
    }

    /// Signs of one kind in a row, with the backslashes before and between them.
    private struct Run {
        let sign: Character
        let count: Int
        let raw: Range<Int>
        let first: Int
        var escaped = false
        var forced = false
        var opens = false
        var closes = false
        let before: Character?
        let after: Character?
        /// The signs no pair has taken yet.
        var left: Range<Int>
    }

    init(_ s: [Character], mentions: [String: String] = [:], inLabel: Bool = false) {
        let names =
            inLabel || mentions.isEmpty || !s.contains("@")
            ? [] : mentions.sorted { $0.key.count > $1.key.count }.map { (name: Array("@" + $0.key), id: $0.value) }
        let codes = Self.codeEnds(s)
        lazy var brackets = Self.brackets(s, codes: codes, escaped: false)
        lazy var escapedBrackets = Self.brackets(s, codes: codes, escaped: true)
        var pieces: [Piece] = []
        var runs: [Run] = []
        var text = ""
        func at(_ i: Int) -> Character? { s.indices.contains(i) ? s[i] : nil }
        func put(_ part: Part) {
            if !text.isEmpty { pieces.append(.part(Part(text: text))) }
            text = ""
            pieces.append(.part(part))
        }

        var i = 0
        while i < s.count {
            let from = i
            while i < s.count, !Self.isSpecial(s[i]) { i += 1 }
            text.append(contentsOf: s[from..<i])
            guard i < s.count else { break }
            switch s[i] {
            case Self.joiner where at(i + 1) == "`" && codes[i + 1] != nil,
                Self.joiner where inLabel && i + 1 == s.count,
                Self.joiner where at(i + 1) == "[" && !inLabel && Self.link(s, at: i + 1, brackets: brackets) != nil:
                i += 1
            case "`":
                let n = Self.ticks(s, at: i)
                if let end = codes[i] {
                    var code = s[(i + n)..<(end - n)]
                    // The blanks that keep a code's own backticks from the span's.
                    if code.count > 2, code.first == " ", code.last == " ", code.contains(where: { $0 != " " }) {
                        code = code.dropFirst().dropLast()
                    }
                    put(Part(text: String(code), marks: ["code"]))
                    spans.append(Span(mark: "code", open: i..<(i + n), close: (end - n)..<end))
                    i = end
                } else {
                    text.append(contentsOf: s[i..<(i + n)])
                    i += n
                }
            case "\\" where at(i + 1) == "`":
                let n = Self.ticks(s, at: i + 1)
                let sure = at(i + 1 + n) == Self.joiner
                if !sure, codes[i + 1] == nil { text.append("\\") }
                text.append(contentsOf: s[(i + 1)..<(i + 1 + n)])
                i += 1 + n + (sure ? 1 : 0)
            case "\\" where inLabel && (at(i + 1) == "[" || at(i + 1) == "]"):
                text.append(s[i + 1])
                i += 2
            case "\\" where at(i + 1) == "[":
                let sure = at(i + 2) == Self.joiner
                let escape = sure || Self.link(s, at: i + 1, brackets: escapedBrackets) != nil
                text.append(escape ? "[" : "\\")
                i += sure ? 3 : escape ? 2 : 1
            case "[" where !inLabel:
                guard let link = Self.link(s, at: i, brackets: brackets) else { fallthrough }
                let label = MarkdownLine(Array(s[link.label]), inLabel: true)
                for var part in label.parts {
                    part.href = link.href
                    put(part)
                }
                let by = link.label.lowerBound
                spans.append(Span(mark: "link", open: i..<by, close: link.label.upperBound..<link.end))
                spans += label.spans.map {
                    Span(
                        mark: $0.mark, open: ($0.open.lowerBound + by)..<($0.open.upperBound + by),
                        close: ($0.close.lowerBound + by)..<($0.close.upperBound + by))
                }
                i = link.end
            case "h" where !inLabel:
                guard let end = Self.addressEnd(s, at: i) else { fallthrough }
                let address = String(s[i..<end])
                put(Part(text: address, href: address))
                i = end
            case "@":
                guard let (name, id) = names.first(where: { $0.name.count > 1 && s[i...].starts(with: $0.name) }) else {
                    fallthrough
                }
                put(Part(text: String(name), mention: id))
                i += name.count
            case "*", "_", "~", "\\", Self.joiner:
                guard let run = Self.run(s, at: i) else { fallthrough }
                i = run.raw.upperBound
                if run.escaped, s[run.raw.upperBound - 1] == Self.joiner {
                    text += String(repeating: run.sign, count: run.count)
                } else if !run.opens, !run.closes {
                    text.append(contentsOf: s[run.raw])
                } else {
                    if !text.isEmpty { pieces.append(.part(Part(text: text))) }
                    text = ""
                    pieces.append(.run(runs.count))
                    runs.append(run)
                }
            default:
                text.append(s[i])
                i += 1
            }
        }
        if !text.isEmpty { pieces.append(.part(Part(text: text))) }

        // The signs a backslash keeps from being read as marks; before any other, it is a backslash.
        var escapes: Set<Int> = []
        if runs.contains(where: \.escaped) {
            var all = runs
            for pair in Self.pairs(&all, escaped: true) { escapes.formUnion([pair.open, pair.close]) }
        }
        var opening: [Int: [String]] = [:]
        var closing: [Int: [String]] = [:]
        for pair in Self.pairs(&runs, escaped: false) {
            let (o, c) = (runs[pair.open].first + pair.opened, runs[pair.close].first + pair.closed)
            for (mark, n, skip) in Self.marks(runs[pair.open].sign, pair.count) {
                opening[pair.open, default: []].append(mark)
                closing[pair.close, default: []].append(mark)
                let inner = o + pair.count - skip
                spans.append(Span(mark: mark, open: (inner - n)..<inner, close: (c + skip)..<(c + skip + n)))
            }
        }
        var depth: [String: Int] = [:]
        var marks: Set<String> = []
        for piece in pieces {
            switch piece {
            case .part(var part):
                if !part.isAtom { part.marks.formUnion(marks) }
                Self.add(part, to: &parts)
            case .run(let r):
                let run = runs[r]
                for mark in closing[r] ?? [] { depth[mark, default: 0] -= 1 }
                marks = Set(depth.filter { $0.value > 0 }.keys)
                let whole = opening[r] == nil && closing[r] == nil && !(run.escaped && escapes.contains(r))
                let rest = whole ? String(s[run.raw]) : String(repeating: run.sign, count: run.left.count)
                if !rest.isEmpty { Self.add(Part(text: rest, marks: marks), to: &parts) }
                for mark in opening[r] ?? [] { depth[mark, default: 0] += 1 }
                marks = Set(depth.filter { $0.value > 0 }.keys)
            }
        }
    }

    private static func add(_ part: Part, to parts: inout [Part]) {
        if let last = parts.last, last.marks == part.marks, last.href == part.href, last.mention == nil,
            part.mention == nil
        {
            parts[parts.count - 1].text += part.text
        } else {
            parts.append(part)
        }
    }

    private static func isSpecial(_ c: Character) -> Bool {
        switch c {
        case "*", "_", "~", "`", "[", "\\", "@", "h", joiner: true
        default: false
        }
    }

    private static func ticks(_ s: [Character], at i: Int) -> Int { s[i...].prefix { $0 == "`" }.count }

    static func longestTicks(_ s: String) -> Int { s.split { $0 != "`" }.map(\.count).max() ?? 0 }

    /// Where each code span that starts at a row of backticks ends: after the next row as long.
    static func codeEnds(_ s: [Character]) -> [Int: Int] {
        var ends: [Int: Int] = [:]
        var next: [Int: Int] = [:]
        var i = s.count
        while i > 0 {
            i -= 1
            guard s[i] == "`" else { continue }
            let end = i + 1
            while i > 0, s[i - 1] == "`" { i -= 1 }
            if i > 0, s[i - 1] == "\\", end < s.count, s[end] == joiner { continue }
            if let close = next[end - i] { ends[i] = close + end - i }
            next[end - i] = i
        }
        return ends
    }

    /// Each "[" and the "]" that closes it. A backslash takes a bracket out of the count, or with `escaped` a "]" only.
    private static func brackets(_ s: [Character], codes: [Int: Int], escaped: Bool) -> [Int: Int] {
        var pairs: [Int: Int] = [:]
        var open: [Int] = []
        var i = 0
        while i < s.count {
            let inert = i > 0 && s[i - 1] == "\\"
            if let end = codes[i], !inert {
                i = end
                continue
            }
            if s[i] == "[", !inert || escaped { open.append(i) }
            if s[i] == "]", !inert, let from = open.popLast() { pairs[from] = i }
            i += 1
        }
        return pairs
    }

    /// The "[label](address)" or "[label](<address>)" at `i`. Brackets in the address pair up, unless that leaves the link
    /// without an end.
    private static func link(
        _ s: [Character], at i: Int, brackets: [Int: Int]
    ) -> (label: Range<Int>, href: String, end: Int)? {
        guard let close = brackets[i], close > i + 1, close + 2 < s.count, s[close + 1] == "(" else { return nil }
        let start = close + 2
        if s[start] == "<" {
            var href = ""
            var e = start + 1
            while e < s.count, s[e] != ">", s[e] != "<" {
                if s[e] == "\\", e + 1 < s.count, s[e + 1] == ">" || s[e + 1] == "<" { e += 1 }
                href.append(s[e])
                e += 1
            }
            if e + 1 < s.count, s[e] == ">", s[e + 1] == ")", !href.isEmpty { return ((i + 1)..<close, href, e + 2) }
        }
        var (depth, e) = (0, start)
        var first: Int?
        while e < s.count, !s[e].isWhitespace {
            if s[e] == "(" { depth += 1 }
            if s[e] == ")" {
                if depth == 0 { break }
                if first == nil { first = e }
                depth -= 1
            }
            e += 1
        }
        guard let end = e < s.count && s[e] == ")" ? e : first, end > start else { return nil }
        return ((i + 1)..<close, String(s[start..<end]), end + 1)
    }

    /// The end of the address at `i`: up to a space, an angle bracket or a closing bracket it did not open, less the
    /// punctuation of the sentence it stands in and the signs of its marks.
    private static func addressEnd(_ s: [Character], at i: Int) -> Int? {
        guard i + 7 < s.count, s[i] == "h", s[i + 1] == "t", s[i + 2] == "t", s[i + 3] == "p" else { return nil }
        let colon = s[i + 4] == "s" ? i + 5 : i + 4
        guard s[colon...].starts(with: "://") else { return nil }
        var end = colon + 3
        var brackets: [Character] = []
        while end < s.count, !s[end].isWhitespace, s[end] != "<", s[end] != ">", s[end] != joiner {
            if s[end] == "(" { brackets.append(")") }
            if s[end] == "[" { brackets.append("]") }
            if s[end] == ")" || s[end] == "]", brackets.popLast() != s[end] { break }
            end += 1
        }
        while end > colon + 3, ".,:;!?'\"*_~".contains(s[end - 1]) { end -= 1 }
        return end > colon + 3 ? end : nil
    }

    /// Writing without spaces between words (Chinese, Japanese, Thai) has marks inside what would be a word.
    private static func isWord(_ c: Character?) -> Bool {
        guard let c, let u = c.unicodeScalars.first?.value else { return false }
        return c == "_" || (c.isLetter || c.isNumber) && (u < 0xE00 || (0x1E00..<0x2000).contains(u))
    }

    /// The row of signs at `i`, and whether it can open or close a mark there.
    private static func run(_ s: [Character], at i: Int) -> Run? {
        var j = s[i] == joiner ? i + 1 : i
        let first = j
        guard j < s.count, case let sign = s[j] == "\\" && j + 1 < s.count ? s[j + 1] : s[j],
            sign == "*" || sign == "_" || sign == "~"
        else { return nil }
        var (count, escaped) = (0, false)
        while j < s.count {
            if s[j] == sign {
                j += 1
            } else if s[j] == "\\", j + 1 < s.count, s[j + 1] == sign {
                escaped = true
                j += 2
            } else {
                break
            }
            count += 1
        }
        // Two signs may share the joiner between them.
        let (left, right) = (first > i || i > 0 && s[i - 1] == joiner, j < s.count && s[j] == joiner)
        let before = i > 0 ? s[i - 1] : nil
        // A backslash that escapes the next sign is not that sign's neighbour.
        let next = j + 1 < s.count && s[j] == "\\" && "*_~`[".contains(s[j + 1]) ? j + 1 : j
        let after = next < s.count ? s[next] : nil
        var run = Run(
            sign: sign, count: count, raw: i..<(right ? j + 1 : j), first: first, before: before, after: after,
            left: 0..<count)
        run.escaped = escaped
        run.forced = left || right
        let known = sign == "*" ? count <= 3 : sign == "_" ? count == 1 : count == 2
        guard known else { return run }
        if run.forced {
            (run.opens, run.closes) = (left, right)
            return run
        }
        let single = sign != "~" && count == 1
        if let after, !after.isWhitespace {
            // A file pattern, a schedule or a formula goes on with one of these, bold or italic text seldom.
            run.opens = !(single ? ".,;:!?)]}/\\|=-+%^>&" : ",;)]}\\|=").contains(after)
            if single, run.opens, let before, !before.isWhitespace {
                run.opens =
                    !isWord(before) && !")]}.\\?%^$".contains(before)
                    && (isWord(after) || !after.isASCII || "([{<>\"':*_~".contains(before) || !before.isASCII)
            }
        }
        if let before, !before.isWhitespace {
            run.closes = true
            if let after {
                let pattern = after == "." && next + 1 < s.count && isWord(s[next + 1])
                let open = !isWord(before) && (single ? "/\\[{($-=" : "/\\").contains(after)
                let power = !single && (isWord(before) || before == ")") && after.isNumber
                run.closes = !(single && isWord(after)) && !open && !power && !(pattern && (single || !isWord(before)))
            }
            if single, "/\\|([{=-+<".contains(before) { run.closes = false }
        }
        return run
    }

    /// The marks `count` of a sign stand for, each with how many signs it takes and how many lie inside them.
    private static func marks(_ sign: Character, _ count: Int) -> [(mark: String, signs: Int, skip: Int)] {
        if sign == "~" { return [("strike", 2, 0)] }
        return count == 1 ? [("em", 1, 0)] : count == 2 ? [("strong", 2, 0)] : [("em", 1, 0), ("strong", 2, 1)]
    }

    /// Each closing run with the nearest one that can open for it, and how many of their signs pair up.
    private static func pairs(
        _ runs: inout [Run], escaped: Bool
    ) -> [(open: Int, opened: Int, close: Int, closed: Int, count: Int)] {
        var pairs: [(open: Int, opened: Int, close: Int, closed: Int, count: Int)] = []
        var open: [Int] = []
        for c in runs.indices where escaped || !runs[c].escaped {
            // ponytail: looks back over a hundred open signs, so a line of thousands that never close stays quick.
            while runs[c].closes, !runs[c].left.isEmpty,
                let at = open.suffix(100).lastIndex(where: { fit(runs[$0], runs[c]) })
            {
                let o = open[at]
                let n = min(runs[o].left.count, runs[c].left.count)
                pairs.append((o, runs[o].left.upperBound - n, c, runs[c].left.lowerBound, n))
                runs[o].left.removeLast(n)
                runs[c].left.removeFirst(n)
                open.removeSubrange((runs[o].left.isEmpty ? at : at + 1)...)
            }
            if runs[c].opens, !runs[c].left.isEmpty { open.append(c) }
        }
        return pairs
    }

    private static func fit(_ o: Run, _ c: Run) -> Bool {
        guard o.sign == c.sign, o.left.count == c.left.count || o.count == 3 || c.count == 3, o.forced == c.forced
        else { return false }
        if o.forced || o.sign != "*" { return true }
        let product =
            (isWord(o.before) || o.before == ")" || o.before == "]")
            && (isWord(c.after) || c.after == "(" || c.after == "[")
        return !product && !(o.after == "/" && c.before == "/") && !(o.before == "/" && c.after == "/")
    }

    // MARK: Writing

    /// Markdown that reads back as `parts`: as plain as it can be, with a backslash only where a sign in the text would
    /// be read as markup. What still reads differently gets a `joiner` beside each sign, and at the last its text alone.
    static func markdown(_ parts: [Part], mentions: [String: String]) -> String {
        if parts.allSatisfy({ $0.marks.isEmpty && $0.href == nil && $0.mention == nil && isPlain($0.text[...]) }) {
            return parts.map(\.text).joined()
        }
        var want: [Part] = []
        for var part in parts {
            if part.isAtom { part.marks.formIntersection(["code"]) }
            if part.isAtom || part.href != nil {
                add(part, to: &want)
            } else {
                for piece in addresses(in: part) { add(piece, to: &want) }
            }
        }
        // A code span or a mention between two bold parts stands inside one pair of signs.
        var shown = want
        var i = 0
        while i < want.count {
            guard want[i].isAtom else {
                i += 1
                continue
            }
            let end = want[i...].firstIndex { !$0.isAtom } ?? want.count
            if i > 0, end < want.count {
                for k in i..<end { shown[k].marks.formUnion(want[i - 1].marks.intersection(want[end].marks)) }
            }
            // So does one parted by a blank in bold from the bold text on its one side.
            if i > 0, want[i - 1].text.last?.isWhitespace == true { shown[i].marks.formUnion(want[i - 1].marks) }
            if end < want.count, want[end].text.first?.isWhitespace == true {
                shown[end - 1].marks.formUnion(want[end].marks)
            }
            i = end
        }
        shown = trimmed(shown)
        lazy var settled = trimmed(want)
        func reads(_ out: [Character]) -> MarkdownLine? {
            let line = MarkdownLine(out, mentions: mentions)
            return line.parts == want || trimmed(line.parts) == settled ? nil : line
        }
        let signs: [Character] = want.contains { $0.marks.contains("em") } ? ["*", "_"] : ["*"]
        for rounds in [0, 4] {
            for em in signs {
                var (out, typed) = signed(shown, em: em, forced: false)
                for round in 0...rounds {
                    guard let line = reads(out) else { return String(out) }
                    guard round < rounds else { break }
                    // A code span or a link is none without its opening sign, a mark without either.
                    var escapes = Set(
                        line.spans.flatMap {
                            [$0.open.lowerBound] + ($0.mark == "code" || $0.mark == "link" ? [] : [$0.close.lowerBound])
                        })
                    escapes.formUnion(codeEnds(out).keys)
                    escapes = escapes.filter { typed[$0] && ($0 == 0 || out[$0 - 1] != "\\" || !typed[$0 - 1]) }
                    guard !escapes.isEmpty else { break }
                    typed = out.indices.flatMap { escapes.contains($0) ? [true, typed[$0]] : [typed[$0]] }
                    out = out.indices.flatMap { escapes.contains($0) ? ["\\", out[$0]] : [out[$0]] }
                }
            }
        }
        let forced = signed(shown, em: "*", forced: true).out
        if reads(forced) == nil { return String(forced) }
        return String(signed([Part(text: want.map(\.text).joined())], em: "*", forced: true).out)
    }

    /// `part` with each address in its text a link, which is how it is read.
    private static func addresses(in part: Part) -> [Part] {
        guard part.text.contains("://") else { return [part] }
        let s = Array(part.text)
        var out: [Part] = []
        var (from, i) = (0, 0)
        while i < s.count {
            guard s[i] == "h", let end = addressEnd(s, at: i) else {
                i += 1
                continue
            }
            if i > from { out.append(Part(text: String(s[from..<i]), marks: part.marks)) }
            let address = String(s[i..<end])
            out.append(Part(text: address, marks: part.marks, href: address))
            (from, i) = (end, end)
        }
        if from < s.count { out.append(Part(text: String(s[from...]), marks: part.marks)) }
        return out
    }

    /// `parts` with the blanks at the ends of each mark outside it: no sign opens or closes beside one.
    private static func trimmed(_ parts: [Part]) -> [Part] {
        var parts = parts
        for mark in ["strong", "em", "strike"] where parts.contains(where: { $0.marks.contains(mark) }) {
            var out: [Part] = []
            var i = 0
            while i < parts.count {
                let end = parts[i...].firstIndex { !$0.marks.contains(mark) } ?? parts.count
                guard end > i else {
                    add(parts[i], to: &out)
                    i += 1
                    continue
                }
                var run = parts[i..<end]
                var tail: [Part] = []
                while var part = run.last, !part.isAtom, part.text.last?.isWhitespace == true {
                    run.removeLast()
                    let text = part.text
                    let kept = text[..<(text.lastIndex { !$0.isWhitespace }.map(text.index(after:)) ?? text.startIndex)]
                    if !kept.isEmpty {
                        part.text = String(kept)
                        run.append(part)
                    }
                    part.text = String(text[kept.endIndex...])
                    part.marks.remove(mark)
                    tail.insert(part, at: 0)
                }
                while var part = run.first, !part.isAtom, part.text.first?.isWhitespace == true {
                    run.removeFirst()
                    let kept = part.text.drop { $0.isWhitespace }
                    var lead = part
                    lead.text = String(part.text[..<kept.startIndex])
                    lead.marks.remove(mark)
                    add(lead, to: &out)
                    part.text = String(kept)
                    if !kept.isEmpty { run.insert(part, at: run.startIndex) }
                }
                for part in run + tail { add(part, to: &out) }
                i = end
            }
            parts = out
        }
        return parts
    }

    /// `parts` between their signs, the mark that goes on longest outermost, and which characters are the text's own.
    private static func signed(_ parts: [Part], em: Character, forced: Bool) -> (out: [Character], typed: [Bool]) {
        var out: [Character] = []
        var typed: [Bool] = []
        func put(_ s: some Collection<Character>, typed own: Bool = false) {
            out.append(contentsOf: s)
            typed.append(contentsOf: repeatElement(own, count: s.count))
        }
        func sign(_ mark: String) -> String { mark == "strong" ? "**" : mark == "em" ? String(em) : "~~" }
        func has(_ mark: String, _ i: Int, like part: Part) -> Bool {
            mark == "link" ? parts[i].href == part.href : parts[i].marks.contains(mark)
        }
        let linked = parts.contains { $0.text.contains("](") }
        var stack: [String] = []
        var escapesBrackets = false
        for (i, part) in parts.enumerated() {
            let last = i > 0 ? parts[i - 1] : nil
            let bare = part.href != nil && isBare(parts, at: i)
            var need = part.marks.subtracting(["code"])
            if part.href != nil, !bare { need.insert("link") }
            if let from = stack.firstIndex(where: { !need.contains($0) || $0 == "link" && last?.href != part.href }) {
                close(stack[from...], href: last?.href)
                stack.removeSubrange(from...)
            }
            let order = ["strong", "em", "strike", "link"]
            let opens = order.filter { need.contains($0) && !stack.contains($0) }.map { mark in
                (mark, parts[i...].indices.prefix { has(mark, $0, like: part) }.count)
            }.sorted { $0.1 > $1.1 }.map(\.0)
            for (n, mark) in opens.enumerated() {
                if mark == "link" {
                    let label = parts[i...].prefix { $0.href == part.href }.filter { !$0.isAtom }.map(\.text).joined()
                    escapesBrackets = !isBalanced(label)
                    put(forced ? [joiner, "["] : ["["])
                } else {
                    let merges = n > 0 && sign(opens[n - 1]).first == sign(mark).first && opens[n - 1] != "link"
                    if forced, !merges { put([joiner]) }
                    put(sign(mark))
                }
            }
            stack += opens
            if part.marks.contains("code") {
                let ticks = ticks(around: part.text)
                put((forced ? String(joiner) : "") + ticks.open + part.text + ticks.close)
            } else if part.mention != nil || bare {
                put(part.text)
            } else {
                text(Array(part.text), inLabel: stack.contains("link"))
            }
        }
        close(stack[...], href: parts.last?.href)
        return (out, typed)

        func close(_ marks: ArraySlice<String>, href: String?) {
            var before: Character?
            // A backslash of the text's own would take the sign for an escaped one.
            if forced, !marks.isEmpty, out.last == "\\" { put([joiner]) }
            for mark in marks.reversed() {
                if mark == "link" {
                    if before != nil, forced { put([joiner]) }
                    before = nil
                    // "\]" would keep the label open.
                    if out.last == "\\" { put([joiner]) }
                    put("](" + destination(href ?? "") + ")")
                } else {
                    let signs = sign(mark)
                    if forced, let before, before != signs.first { put([joiner]) }
                    put(signs)
                    before = signs.first
                }
            }
            if forced, before != nil { put([joiner]) }
        }
        func text(_ s: [Character], inLabel: Bool) {
            guard forced || inLabel && escapesBrackets else { return put(s, typed: true) }
            var i = 0
            while i < s.count {
                let c = s[i]
                let end = s[i...].firstIndex { $0 != c } ?? s.count
                if inLabel, escapesBrackets, c == "[" || c == "]" {
                    put(["\\", c], typed: true)
                    i += 1
                } else if forced, !inLabel, linked, c == "[" {
                    put(["\\", c, joiner], typed: true)
                    i += 1
                } else if forced, "*_~`".contains(c),
                    c == "`" || end == s.count || !s[end].isWhitespace
                        || (i == 0 ? out.last : s[i - 1])?.isWhitespace == false
                {
                    if out.last == c { put([joiner]) }
                    put(["\\"] + s[i..<end] + [joiner], typed: true)
                    i = end
                } else {
                    put(s[i..<end], typed: true)
                    i = end
                }
            }
        }
    }

    /// The backticks around `code`, with a blank where they would touch its own.
    fileprivate static func ticks(around code: String) -> (open: String, close: String) {
        let fence = String(repeating: "`", count: fenceLength(code))
        let pad =
            code.hasPrefix("`") || code.hasSuffix("`")
            || code.count > 2 && code.hasPrefix(" ") && code.hasSuffix(" ") && code.contains { $0 != " " }
        return pad ? (fence + " ", " " + fence) : (fence, fence)
    }

    /// The shortest row of backticks that `code` does not hold.
    private static func fenceLength(_ code: String) -> Int {
        let held = Set(code.split { $0 != "`" }.map(\.count))
        return (1...).first { !held.contains($0) }!
    }

    /// Whether the address at `i` reads back as its own link without brackets, whatever follows it.
    private static func isBare(_ parts: [Part], at i: Int) -> Bool {
        let part = parts[i]
        guard part.text == part.href, !part.isAtom, i == 0 || parts[i - 1].href != part.href else { return false }
        var s = Array(part.text)
        let length = s.count
        for k in parts.indices[(i + 1)...] {
            if parts[k].href == part.href, k == i + 1 { return false }
            if parts[k].marks != parts[k - 1].marks { s.append("*") }
            if parts[k].href != nil { s.append("[") }
            let word = parts[k].text.prefix { !$0.isWhitespace }
            s.append(contentsOf: word)
            if word.endIndex < parts[k].text.endIndex { break }
        }
        return addressEnd(s, at: 0) == length
    }

    /// Whether the brackets in a link's label pair up without a backslash.
    private static func isBalanced(_ label: String) -> Bool {
        var depth = 0
        var last: Character = " "
        for c in label {
            if c == "[" || c == "]", last == "\\" { return false }
            if c == "[" { depth += 1 }
            if c == "]" { depth -= 1 }
            if depth < 0 { return false }
            last = c
        }
        return depth == 0
    }

    private static func destination(_ href: String) -> String {
        var depth = 0
        for c in href {
            if c == "(" { depth += 1 }
            if c == ")" { depth -= 1 }
            if depth < 0 || c.isWhitespace { break }
        }
        if depth == 0, !href.contains(where: \.isWhitespace), !href.hasPrefix("<") { return href }
        return "<" + href.replacing(/[<>]/) { "\\" + $0.0 } + ">"
    }
}

// MARK: - Formatting commands

extension ADFNode {
    /// What a formatting command puts in place of `range` in `text`: the selected words in `mark`'s signs ("strong",
    /// "em", "strike", "code" or "link"), or out of them where they all stand in them. Each line, item and table cell
    /// gets signs of its own, tight around its words, and `selected` counts out the words in `new`. nil where there is
    /// nothing to change, as in a code block.
    static func formatting(
        _ text: String, _ selection: Range<String.Index>, _ mark: String
    ) -> (range: Range<String.Index>, new: String, selected: Range<Int>)? {
        guard !selection.isEmpty else { return formatting(text, caret: selection.lowerBound, mark) }
        var edits: [FormatEdit] = []
        for on in [false, true] where edits.isEmpty {
            for words in formattable(text, selection) {
                let line = Array(words.base)
                let from = words.base.distance(from: words.base.startIndex, to: words.startIndex)
                let core = from..<(from + words.count)
                guard let edit = on ? formatted(line, core, mark) : unformatted(line, core, mark) else {
                    // One without the mark: the command gives it to all.
                    if on { continue }
                    edits = []
                    break
                }
                edits.append(FormatEdit(start: words.base.startIndex, line: line, steps: edit))
            }
        }
        guard let first = edits.first, let last = edits.last else { return nil }
        let end = text.index(last.start, offsetBy: last.line.count)
        var (new, selected) = ("", 0..<0)
        for (i, edit) in edits.enumerated() {
            let (changed, words) = applied(edit.steps, to: edit.line)
            if i == 0 { selected = words.lowerBound..<words.upperBound }
            if i == edits.count - 1 { selected = selected.lowerBound..<(new.count + words.upperBound) }
            new += String(changed)
            if i + 1 < edits.count {
                new += text[text.index(edit.start, offsetBy: edit.line.count)..<edits[i + 1].start]
            }
        }
        return (first.start..<end, new, selected)
    }

    private struct FormatEdit {
        var start: String.Index
        var line: [Character]
        var steps: [FormatStep]
    }

    private enum FormatStep {
        case insert(Int, String)
        case delete(Range<Int>)
        /// Where the words start and end.
        case edge(Int)

        var at: Int {
            switch self {
            case .insert(let i, _), .edge(let i): i
            case .delete(let r): r.lowerBound
            }
        }
    }

    private static func applied(_ steps: [FormatStep], to line: [Character]) -> ([Character], words: Range<Int>) {
        var (out, edges, i): ([Character], [Int], Int) = ([], [], 0)
        for step in steps.sorted(by: { $0.at < $1.at }) {
            if step.at > i {
                out += line[i..<step.at]
                i = step.at
            }
            switch step {
            case .insert(_, let signs): out += signs
            case .delete(let r): i = max(i, r.upperBound)
            case .edge: edges.append(out.count)
            }
        }
        return (out + line[i...], edges[0]..<edges[1])
    }

    /// The selected words of each paragraph line, heading, item and table cell, without the blanks around them. Each
    /// is a slice of the text it stands in. Code blocks have none.
    private static func formattable(_ text: String, _ selection: Range<String.Index>) -> [Slice<Substring>] {
        var fence = 0
        var out: [Slice<Substring>] = []
        for line in text[..<(text[selection.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex)]
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        {
            if fence > 0 {
                if trimmed(line).hasPrefix(String(repeating: "`", count: fence)) { fence = 0 }
                continue
            }
            var content = [trimmed(line)]
            while let inner = content.first, let start = start(of: inner, next: nil) {
                switch start {
                case .quote: content = [trimmed(inner.dropFirst())]
                case .heading(_, let text): content = [text]
                case .item(let marker): content = [marker.text]
                case .rule, .table: content = []
                case .fence(let ticks, _): (fence, content) = (ticks, [])
                }
                if case .item = start, case .fence(let ticks, _) = Self.start(of: content[0], next: nil) {
                    (fence, content) = (ticks, [])
                }
                // An item's or a heading's text starts nothing more.
                if case .quote = start { continue }
                break
            }
            guard line.endIndex > selection.lowerBound else { continue }
            if let row = content.first, row.first == "|" {
                content = row.split { $0 == "|" }.map(trimmed)
                // "\|" is a pipe of the cell's own.
                for i in content.indices.dropLast().reversed() where row[..<content[i + 1].startIndex].hasSuffix("\\|")
                {
                    content[i] = row[content[i].startIndex..<content[i + 1].endIndex]
                    content.remove(at: i + 1)
                }
                content.removeAll { $0.allSatisfy { ":- ".contains($0) } }
            }
            for part in content {
                let (from, to) = (max(part.startIndex, selection.lowerBound), min(part.endIndex, selection.upperBound))
                guard from < to, let first = part[from..<to].firstIndex(where: { !$0.isWhitespace }) else { continue }
                let last = part[from..<to].lastIndex { !$0.isWhitespace }!
                out.append(Slice(base: part, bounds: first..<part.index(after: last)))
            }
        }
        return out
    }

    /// The steps that take `words` out of the signs of `mark` they stand in, leaving the rest of its text in them; nil
    /// where they stand in none.
    private static func unformatted(_ line: [Character], _ words: Range<Int>, _ mark: String) -> [FormatStep]? {
        let spans = MarkdownLine(line).spans
        guard
            let span = spans.first(where: {
                $0.mark == mark && $0.outer.lowerBound <= words.lowerBound && words.upperBound <= $0.outer.upperBound
            })
        else { return nil }
        let inner = span.inner
        var words = words.clamped(to: inner)
        if words.isEmpty || mark == "code" || mark == "link" { words = inner }
        // Other marks' signs around the words are no text of the span's.
        let signs = spans.filter { $0.inner.lowerBound <= words.lowerBound && words.upperBound <= $0.inner.upperBound }
        func isText(_ i: Int) -> Bool {
            !line[i].isWhitespace && !signs.contains { $0.open.contains(i) || $0.close.contains(i) }
        }
        let before = (inner.lowerBound..<words.lowerBound).last(where: isText)
        let after = (words.upperBound..<inner.upperBound).first(where: isText)
        return [
            before.map { .insert($0 + 1, String(line[span.close])) } ?? .delete(span.open), .edge(words.lowerBound),
            .edge(words.upperBound), after.map { .insert($0, String(line[span.open])) } ?? .delete(span.close),
        ]
    }

    /// The steps that put `words` in the signs of `mark`, in place of any inside; nil for code, which takes no mark but a
    /// link.
    private static func formatted(_ line: [Character], _ words: Range<Int>, _ mark: String) -> [FormatStep]? {
        let spans = MarkdownLine(line).spans
        var words = words
        // Signs pair up inside one another only: a mark cut by the selection goes in whole.
        while let cut = spans.first(where: {
            let inside = $0.inner.lowerBound <= words.lowerBound && words.upperBound <= $0.inner.upperBound
            let within = words.lowerBound <= $0.outer.lowerBound && $0.outer.upperBound <= words.upperBound
            return $0.outer.overlaps(words) && !within && (!inside || $0.mark == "code" || $0.mark == mark)
        }) {
            words = min(words.lowerBound, cut.outer.lowerBound)..<max(words.upperBound, cut.outer.upperBound)
        }
        if mark != "link", mark != "code", spans.contains(where: { $0.mark == "code" && $0.outer == words }) {
            return nil
        }
        let old = spans.filter { $0.mark == mark && $0.outer.overlaps(words) }.flatMap { [$0.open, $0.close] }
            .map(FormatStep.delete)
        func steps(_ open: String, _ close: String) -> [FormatStep] {
            [.insert(words.lowerBound, open), .edge(words.lowerBound)] + old
                + [.edge(words.upperBound), .insert(words.upperBound, close)]
        }
        if mark == "code" {
            let (bare, inner) = applied(steps("", ""), to: line)
            let ticks = MarkdownLine.ticks(around: String(bare[inner]))
            return steps(ticks.open, ticks.close)
        }
        let (open, close) = signs(of: mark)
        let plain = steps(open, close)
        let (new, inner) = applied(plain, to: line)
        if mark == "link" || MarkdownLine(new).spans.contains(where: { $0.mark == mark && $0.inner == inner }) {
            return plain
        }
        // Part of a word, say, where the signs alone would stay text.
        return steps(String(MarkdownLine.joiner) + open, close + String(MarkdownLine.joiner))
    }

    private static func signs(of mark: String) -> (open: String, close: String) {
        switch mark {
        case "strong": ("**", "**")
        case "em": ("*", "*")
        case "strike": ("~~", "~~")
        case "code": ("`", "`")
        default: ("[", "](https://)")
        }
    }

    /// With nothing selected: a pair of signs with the caret between them, or out of the ones it stands in. At the end of
    /// marked text the caret goes past its signs.
    private static func formatting(
        _ text: String, caret: String.Index, _ mark: String
    ) -> (range: Range<String.Index>, new: String, selected: Range<Int>)? {
        let (open, close) = signs(of: mark)
        let end = text[caret...].firstIndex(where: \.isNewline) ?? text.endIndex
        let start = text[..<caret].lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex
        if mark != "link", let sign = open.first {
            let around = min(
                text[start..<caret].reversed().prefix { $0 == sign }.count,
                text[caret..<end].prefix { $0 == sign }.count)
            if mark == "em" ? around % 2 == 1 : mark == "strong" ? around == 2 || around == 3 : around == open.count {
                let range = text.index(caret, offsetBy: -open.count)..<text.index(caret, offsetBy: close.count)
                return (range, "", 0..<0)
            }
        }
        // A character in the caret's place finds the text it stands in, and none in a code block.
        var probe = text
        probe.insert("x", at: caret)
        let at = probe.index(probe.startIndex, offsetBy: text.distance(from: text.startIndex, to: caret))
        guard let words = formattable(probe, at..<probe.index(after: at)).first else { return nil }
        var line = Array(words.base)
        let i = words.base.distance(from: words.base.startIndex, to: words.startIndex)
        line.remove(at: i)
        if let span = MarkdownLine(line).spans.first(where: {
            $0.mark == mark && $0.outer.lowerBound < i && i < $0.outer.upperBound
        }) {
            guard i >= span.inner.upperBound else { return nil }
            let after = text.index(caret, offsetBy: span.close.upperBound - i)
            return (
                caret..<after, String(text[caret..<after]), (span.close.upperBound - i)..<(span.close.upperBound - i)
            )
        }
        return (caret..<caret, open + close, open.count..<open.count)
    }
}
