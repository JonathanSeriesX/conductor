import Foundation

// Jira Server / Data Center keeps descriptions, comments and work-log notes as wiki markup where Cloud keeps ADF.
// Read, the markup becomes the same document the Cloud path renders; written, a document goes back as markup.
// What it covers: headings, lists (nested, mixed), {code}/{noformat}, {quote}/bq., {panel}, ----, tables, images,
// *bold* _italic_ -strike- +underline+ {{monospace}} ^sup^ ~sub~ ??cite??, {color}, links, mentions, emoticons,
// dashes, \\ breaks. The rules are the ones Jira Data Center's own renderer follows, measured against it (CON-483).
//
// What the document model has no place for rides along in a `wiki` attribute and is written back from it: a macro's
// parameters, an image's properties, a colour's name. A `wiki` mark holds the source of text that stands for markup
// Conductor does not read, such as another app's macro.

extension ADFNode {
    /// Wiki markup → ADF.
    static func document(wiki: String) -> ADFNode {
        let text = wiki.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var reader = WikiReader()
        return ADFNode(type: "doc", version: 1, content: reader.blocks(reader.macros(text)))
    }

    /// ADF → wiki markup, for a description, comment or work-log note sent to Jira Server.
    var wiki: String { WikiWriter.settled(WikiWriter.blocks(content ?? [])) }

    /// Usernames of the people a Server document mentions.
    var mentionIDs: Set<String> {
        var ids = Set((content ?? []).flatMap(\.mentionIDs))
        if type == "mention", let id = attr("id") { ids.insert(id) }
        return ids
    }

    /// Mentions read from markup show "@username"; this puts the person's name there instead.
    func namingMentions(_ names: [String: String]) -> ADFNode {
        var n = self
        if type == "mention", let id = attr("id"), let name = names[id], attr("text") == "@" + id {
            n.attrs?["text"] = .string("@" + name)
        }
        n.content = content?.map { $0.namingMentions(names) }
        return n
    }

    /// The node with `mark` outside the ones it has; for an image, on its file. A break and a block take none.
    fileprivate func marked(_ mark: ADFMark) -> ADFNode {
        var n = self
        if type == "mediaSingle" {
            n.content = content?.map { $0.marked(mark) }
        } else if type == "media" || type != "hardBreak" && WikiSyntax.inlineTypes.contains(type) {
            n.marks = [mark] + (marks ?? [])
        }
        return n
    }
}

/// What the reader and the writer share.
private enum WikiSyntax {
    static let inlineTypes: Set<String> = [
        "text", "hardBreak", "mention", "emoji", "inlineCard", "status", "date", "mediaInline", "inlineExtension",
    ]

    /// The marks with a sign of their own, in the order the writer opens them.
    static let phrases: [(sign: String, close: String, mark: ADFMark)] = [
        ("*", "*", ADFMark(type: "strong", attrs: nil)), ("_", "_", ADFMark(type: "em", attrs: nil)),
        ("??", "??", ADFMark(type: "em", attrs: ["wiki": .string("??")])),
        ("-", "-", ADFMark(type: "strike", attrs: nil)), ("+", "+", ADFMark(type: "underline", attrs: nil)),
        ("^", "^", ADFMark(type: "subsup", attrs: ["type": .string("sup")])),
        ("~", "~", ADFMark(type: "subsup", attrs: ["type": .string("sub")])),
        ("{{", "}}", ADFMark(type: "code", attrs: nil)),
    ]

    /// Jira's emoticons, longest first, as the emoji nearest to its pictures.
    static let emoticons: [(String, String)] = [
        ("(flagoff)", "🏳️"), ("(flag)", "🚩"), ("(off)", "🔅"), ("(on)", "💡"), ("(*r)", "🔴"), ("(*g)", "🟢"),
        ("(*b)", "🔵"), ("(*y)", "⭐"), ("(*)", "⭐"), ("(y)", "👍"), ("(n)", "👎"), ("(i)", "ℹ️"), ("(/)", "✅"),
        ("(x)", "❌"), ("(!)", "⚠️"), ("(+)", "➕"), ("(-)", "⛔"), ("(?)", "❓"), (":-)", "🙂"), (";-)", "😉"),
        (":-(", "🙁"), (":)", "🙂"), (";)", "😉"), (":(", "🙁"), (":P", "😛"), (":p", "😛"), (":D", "😃"),
    ]

    /// A letter or digit by Jira's word boundaries: a sign next to one opens or closes nothing.
    static let word = #"[\p{L}\p{Nd}]"#
    /// An issue's key, which Jira links before it reads the signs around it: no word to them.
    static let key = #"[A-Z][A-Z0-9_]{1,30}-[0-9]{1,9}"#
    static let afterEmoticon = ")(?:(?!\(word))|(?=\(key)))"
    static let schemes = "(?:https?|ftps?|irc|nntp|news|file)://"

    // Jira settles every backslash before it reads other markup, and so does this: an escaped character, a backslash
    // that stands for itself and a `\\` break each become a private-use character (U+10F000 plus the ASCII one) that
    // no rule here takes for markup, and `restored` turns them back.
    static let escaped: UInt32 = 0x10F000
    /// The same for the signs the writer puts out, beside text still to be escaped.
    static let markup: UInt32 = 0x10E000
    /// The reader's marks: an even one opens a phrase, the next closes it.
    static let mark: UInt32 = 0x10C000
    /// The reader's finished nodes, by their place in `tokens`.
    static let token: UInt32 = 0x100000

    static let backslash = standIn("\\")
    static let lineBreak = standIn("\n")
    /// What a backslash escapes in Jira. Before anything else it stands for itself.
    static let escapable = "!#%()*+-?@[]^_{|}~"

    static func standIn(_ s: some StringProtocol, _ base: UInt32 = escaped) -> String {
        s.unicodeScalars.reduce(into: "") {
            $0.unicodeScalars.append($1.isASCII ? Unicode.Scalar(base + $1.value)! : $1)
        }
    }

    static func restored(_ s: some StringProtocol, _ base: UInt32 = escaped) -> String {
        s.unicodeScalars.reduce(into: "") {
            $0.unicodeScalars.append((base..<base + 0x80).contains($1.value) ? Unicode.Scalar($1.value - base)! : $1)
        }
    }

    static func isWord(_ u: Unicode.Scalar?) -> Bool {
        switch u?.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: true
        default: false
        }
    }
}

/// A regular expression with Java's and ICU's common rules. `needs`: a character every match has, looked for first.
private struct Pattern: Sendable {
    private let regex: NSRegularExpression
    private let needs: Unicode.Scalar?

    init(_ pattern: String, needs: Unicode.Scalar? = nil) {
        regex = try! NSRegularExpression(pattern: pattern)
        self.needs = needs
    }

    struct Match {
        let text: NSString
        let result: NSTextCheckingResult
        subscript(i: Int) -> String? {
            let r = result.range(at: i)
            return r.location == NSNotFound ? nil : text.substring(with: r)
        }
    }

    func matches(in s: String) -> [Match] {
        if let needs, !s.unicodeScalars.contains(needs) { return [] }
        let text = s as NSString
        return regex.matches(in: s, range: NSRange(location: 0, length: text.length))
            .map { Match(text: text, result: $0) }
    }

    func first(in s: String) -> Match? {
        if let needs, !s.unicodeScalars.contains(needs) { return nil }
        let text = s as NSString
        return regex.firstMatch(in: s, range: NSRange(location: 0, length: text.length))
            .map { Match(text: text, result: $0) }
    }

    /// `s` with what `make` gives for each match; nil leaves the match as it is.
    func replace(in s: String, _ make: (Match) -> String?) -> String {
        let found = matches(in: s)
        guard let text = found.first?.text else { return s }
        var out = ""
        var at = 0
        for m in found {
            guard let new = make(m) else { continue }
            let r = m.result.range
            out += text.substring(with: NSRange(location: at, length: r.location - at)) + new
            at = r.upperBound
        }
        return out + text.substring(from: at)
    }
}

// MARK: - Wiki markup → ADF

private struct WikiReader {
    /// Nodes already read: a macro, a link or an image stands in the text as one private-use character.
    private var tokens: [[ADFNode]] = []

    private mutating func token(_ nodes: [ADFNode]) -> String? {
        guard tokens.count < 0xC000 else { return nil }
        tokens.append(nodes)
        return String(Unicode.Scalar(WikiSyntax.token + UInt32(tokens.count - 1))!)
    }

    /// What a character stands for, if it is a token.
    private func tokened(_ u: Unicode.Scalar) -> [ADFNode]? {
        guard u.value >= WikiSyntax.token, u.value - WikiSyntax.token < tokens.count else { return nil }
        return tokens[Int(u.value - WikiSyntax.token)]
    }

    private func isBlock(_ u: Unicode.Scalar) -> Bool {
        tokened(u)?.contains { !WikiSyntax.inlineTypes.contains($0.type) && $0.type != "mediaSingle" } == true
    }

    // MARK: Macros

    /// A "{{" is monospace's, never the start of one.
    private static let macro = Pattern(
        #"(?<!\\)\{\{|\{\{(?=[^{}]*\}\})|(?<!(?<!\\)\\)(?<!\$)\{(?! *\})([^{}:?+$*_~^-](?:[^{}:\\]|\\.)*)(?::((?:[^{}\\]|\\.)*))?\}"#,
        needs: "{")
    private static let macroName = Pattern(#"^[A-Za-z][\w-]*$"#)

    /// The text with every macro read, as Jira does before anything else. A macro runs to the next tag of its name
    /// without parameters, and has no body where there is none.
    mutating func macros(_ text: String) -> String {
        let tags = Self.macro.matches(in: text).filter { $0[1] != nil }
        guard let source = tags.first?.text else { return text }
        var out = ""
        var at = 0
        var unclosed: Set<String> = []
        var i = 0
        while i < tags.count {
            let tag = tags[i]
            let range = tag.result.range
            let name = tag[1]!
            var body: String?
            var end = range.upperBound
            i += 1
            if name != "anchor", !unclosed.contains(name) {
                if let j = tags[i...].firstIndex(where: { $0[2] == nil && $0[1] == name }) {
                    let close = tags[j].result.range
                    body = source.substring(with: NSRange(location: end, length: close.location - end))
                    end = close.upperBound
                    i = j + 1
                } else {
                    unclosed.insert(name)
                }
            }
            let kept = tokens.count
            let nodes = read(name, tag[2], body, tag: tag[0]!)
            tokens.removeSubrange(kept...)
            guard let token = token(nodes) else { break }
            out += source.substring(with: NSRange(location: at, length: range.location - at)) + token
            at = end
        }
        return out + source.substring(from: at)
    }

    private mutating func read(_ macro: String, _ params: String?, _ body: String?, tag: String) -> [ADFNode] {
        let kept: [String: JSONValue] = params.map { ["wiki": .string($0)] } ?? [:]
        let name = macro.lowercased()
        // Shown as a line of its own above a block; the writer leaves it to the macro's parameters.
        let title = Self.parameters(params ?? "")["title"].map {
            let content = inline($0).map { $0.marked(ADFMark(type: "strong", attrs: nil)) }
            return [ADFNode(type: "paragraph", attrs: ["wiki": .string("title")], content: content)]
        }
        switch name {
        case "code", "noformat":
            var lines = (body ?? "").components(separatedBy: "\n")
            // The opening tag's line is empty for a tag on a line of its own; so is the closing line's start.
            if lines.count > 1, lines.first!.allSatisfy(\.isWhitespace) { lines.removeFirst() }
            if lines.last!.allSatisfy(\.isWhitespace) { lines.removeLast() }
            // The language is all a Markdown fence keeps: {noformat} goes there to survive an edit.
            let language = name == "code" ? Self.language(params ?? "") : name
            var attrs = language == params ? [:] : kept
            attrs["language"] = language.map(JSONValue.string)
            return (title ?? []) + [
                ADFNode(
                    type: "codeBlock", attrs: attrs.isEmpty ? nil : attrs,
                    content: lines.isEmpty || lines == [""]
                        ? [] : [ADFNode(type: "text", text: lines.joined(separator: "\n"))])
            ]
        case "quote":
            return [ADFNode(type: "blockquote", content: blocks(macros(body ?? "")))]
        case "panel":
            let type: [String: JSONValue] = ["panelType": .string("info")]
            return [
                ADFNode(
                    type: "panel", attrs: type.merging(kept) { $1 }, content: (title ?? []) + blocks(macros(body ?? ""))
                )
            ]
        case "color":
            // Jira reads no blocks in coloured text, and breaks its lines.
            let nodes = inline(macros(body ?? "").replacingOccurrences(of: "\n", with: WikiSyntax.lineBreak))
            guard let params, !params.isEmpty else { return nodes }
            let hex = Self.color(params)
            var attrs = hex == params ? [:] : kept
            attrs["color"] = hex.map(JSONValue.string)
            return nodes.map { $0.marked(ADFMark(type: "textColor", attrs: attrs)) }
        case "anchor":
            return [ADFNode(type: "inlineExtension", attrs: ["wiki": .string(tag)])]
        default:
            // Jira shows the tags of a macro it does not know, apart from the text around them. Another app may know
            // it, so a tag with a name goes back as markup, and a body of more than a line is read as blocks.
            func shown(_ tag: String) -> ADFNode {
                let mark = ADFMark(type: "wiki", attrs: ["wiki": .string(tag)])
                return ADFNode(type: "text", text: tag, marks: Self.macroName.first(in: name) == nil ? nil : [mark])
            }
            func line(_ content: [ADFNode]) -> ADFNode { ADFNode(type: "paragraph", content: content) }
            guard let body else { return [line([shown(tag)])] }
            let close = shown("{\(macro)}")
            guard body.contains("\n") else { return [line([shown(tag)] + inline(macros(body)) + [close])] }
            return [line([shown(tag)])] + blocks(macros(body)) + [line([close])]
        }
    }

    /// `{code:swift}` or `{code:title=A.java|language=java}`.
    private static func language(_ params: String) -> String? {
        if let l = parameters(params)["language"] { return l }
        return params.split(separator: "|").first { !$0.contains("=") }.map(String.init)
    }

    private static func parameters(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in s.split(separator: "|") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    /// The colour names Jira's editor offers, as the hex ADF stores.
    private static func color(_ s: String) -> String? {
        if s.hasPrefix("#") { return s }
        let named = [
            "red": "#de350b", "green": "#00875a", "blue": "#0052cc", "yellow": "#ff991f", "orange": "#ff8b00",
            "purple": "#5243aa", "gray": "#97a0af", "grey": "#97a0af", "black": "#172b4d", "white": "#ffffff",
            "teal": "#00b8d9",
        ]
        return named[s.lowercased()]
    }

    // MARK: Blocks

    private static let heading = Pattern(#"^h([1-6])\.\s*(.*)$"#)
    private static let listItem = Pattern(#"^ *([*#-]+) +(.*)$"#)

    /// `listed`: the text of a list item, where another marker is text.
    mutating func blocks(_ text: String, listed: Bool = false) -> [ADFNode] {
        let lines = text.components(separatedBy: "\n")
        var out: [ADFNode] = []
        var paragraph: [String] = []
        var i = 0

        func flush() {
            if !paragraph.isEmpty { out += paragraphs(paragraph) }
            paragraph = []
        }
        func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " } }

        while i < lines.count {
            let line = String(lines[i].drop { $0 == " " })
            if line.isEmpty {
                flush()
                i += 1
                continue
            }
            if line.hasPrefix("h"), let m = Self.heading.first(in: line) {
                flush()
                // A heading is one line: a macro Jira does not know stands in it.
                let content = inline(m[2]!.trimmingCharacters(in: .whitespaces))
                    .flatMap { $0.type == "paragraph" ? $0.content ?? [] : [$0] }
                out.append(ADFNode(type: "heading", attrs: ["level": .number(Double(m[1]!)!)], content: content))
                i += 1
                continue
            }
            if line.hasPrefix("bq.") {
                flush()
                out.append(
                    ADFNode(
                        type: "blockquote", attrs: ["wiki": .string("bq")],
                        content: paragraphs([String(line.dropFirst(3))])))
                i += 1
                continue
            }
            if line.hasPrefix("----"), ["----", "-----"].contains(line.trimmingCharacters(in: .whitespaces)) {
                flush()
                out.append(ADFNode(type: "rule"))
                i += 1
                continue
            }
            if line.hasPrefix("|") {
                flush()
                // A row runs on over the next lines until a pipe ends one.
                var rows: [String] = []
                while i < lines.count, !isBlank(lines[i]) {
                    let next = lines[i].trimmingCharacters(in: [" "])
                    if next.hasPrefix("|") {
                        rows.append(next)
                    } else if !rows.last!.hasSuffix("|") {
                        rows[rows.count - 1] += "\n" + next
                    } else {
                        break
                    }
                    i += 1
                }
                out.append(
                    ADFNode(
                        type: "table", attrs: ["isNumberColumnEnabled": .bool(false), "layout": .string("default")],
                        content: rows.map { row($0) }))
                continue
            }
            if !listed, "*#-".contains(line.first!), let m = Self.listItem.first(in: line),
                m[1] == "-" || m[1]!.contains(where: { $0 != "-" })
            {
                flush()
                // Up to a blank line, what starts with no marker belongs to the item above it.
                var items: [(marker: [Character], text: String)] = []
                while i < lines.count, !isBlank(lines[i]) {
                    if let m = Self.listItem.first(in: lines[i]) {
                        items.append((Array(m[1]!), m[2]!))
                    } else {
                        items[items.count - 1].text += "\n" + lines[i]
                    }
                    i += 1
                }
                out += list(items[...], depth: 1)
                continue
            }
            paragraph.append(line)
            i += 1
        }
        flush()
        return out
    }

    /// Consecutive items at `depth` and deeper; a deeper run nests in the item before it.
    private mutating func list(_ items: ArraySlice<(marker: [Character], text: String)>, depth: Int) -> [ADFNode] {
        var out: [ADFNode] = []
        var i = items.startIndex
        while i < items.endIndex {
            let kind = items[i].marker[depth - 1]
            var listItems: [ADFNode] = []
            while i < items.endIndex {
                if items[i].marker.count > depth {
                    let end = items[i...].firstIndex { $0.marker.count <= depth } ?? items.endIndex
                    // A deeper run with no item above it at this depth: an item of its own holds it.
                    if listItems.isEmpty { listItems.append(ADFNode(type: "listItem", content: [])) }
                    listItems[listItems.count - 1].content! += list(items[i..<end], depth: depth + 1)
                    i = end
                    continue
                }
                guard items[i].marker.last == kind else { break }
                let content = blocks(items[i].text, listed: true)
                listItems.append(
                    ADFNode(
                        type: "listItem", content: content.isEmpty ? [ADFNode(type: "paragraph", content: [])] : content
                    ))
                i += 1
            }
            out.append(
                ADFNode(
                    type: kind == "#" ? "orderedList" : "bulletList", attrs: kind == "-" ? ["wiki": .string("-")] : nil,
                    content: listItems))
        }
        return out
    }

    private static let image = #"(?<![\p{L}\p{Nd}\\\x{10F00A}])!([^\s!](?!!)[^\n\t]*?[^\s!])!(?![\p{L}\p{Nd}])"#
    /// Jira reads no file name shorter than this, properties included.
    private static let shortestFile = 5
    /// In these a pipe parts no cells.
    private static let bracketed = Pattern(#"(?<!\\)\[(?:\\[\[\]]|[^\[\]\n])*\]|"# + image, needs: "|")
    private static let cell = Pattern(#"(?<!\\)(\|\|?)((?:[^|]|(?<=\\)\|+)+)"#)
    /// Jira takes the pipe after an escaped one for the end of a header, but keeps the cell open.
    private static let pipes = Pattern(#"\\\|\|+"#)

    /// "||h1||h2||" or "|a|b|", mixed within a row.
    private mutating func row(_ text: String) -> ADFNode {
        let pipe = WikiSyntax.standIn("|", WikiSyntax.markup)
        let masked = Self.bracketed.replace(in: text) { m in
            m[1].map { $0.count < Self.shortestFile } == true ? nil : m[0]!.replacingOccurrences(of: "|", with: pipe)
        }
        var cells: [ADFNode] = []
        for m in Self.cell.matches(in: masked) {
            let text = Self.pipes.replace(in: m[2]!) { _ in "\\|" }
            let content = blocks(text.replacingOccurrences(of: pipe, with: "|"))
            cells.append(
                ADFNode(
                    type: m[1] == "||" || text != m[2] ? "tableHeader" : "tableCell",
                    content: content.isEmpty ? [ADFNode(type: "paragraph", content: [])] : content))
        }
        return ADFNode(type: "tableRow", content: cells)
    }

    /// Lines of one paragraph, joined by breaks; an image or a macro's block stands between paragraphs.
    private mutating func paragraphs(_ lines: [String]) -> [ADFNode] {
        var out: [ADFNode] = []
        var runs: [ADFNode] = []
        var newLine = false
        func flush() {
            while runs.last?.type == "hardBreak" { runs.removeLast() }
            if runs.contains(where: { $0.type != "hardBreak" && $0.text?.allSatisfy(\.isWhitespace) != true }) {
                out.append(ADFNode(type: "paragraph", content: runs))
            }
            runs = []
        }
        func add(_ nodes: [ADFNode]) {
            for node in nodes {
                // Images side by side stay so.
                if node.type == "mediaSingle", !newLine, out.last?.type == "mediaSingle",
                    runs.allSatisfy({ $0.text?.allSatisfy(\.isWhitespace) == true })
                {
                    out[out.count - 1].content! += node.content!
                    runs = []
                    continue
                }
                // A `\\` beside a line's end is that line's own break.
                if newLine, !runs.isEmpty, runs.last!.type != "hardBreak", node.type != "hardBreak" {
                    runs.append(ADFNode(type: "hardBreak"))
                }
                newLine = false
                if WikiSyntax.inlineTypes.contains(node.type) {
                    runs.append(node)
                } else {
                    flush()
                    out.append(node)
                }
            }
        }
        for line in lines {
            newLine = true
            var text = ""
            for u in line.trimmingCharacters(in: .whitespaces).unicodeScalars {
                // No mark runs over a block.
                if isBlock(u) {
                    add(inline(text))
                    add(tokened(u)!)
                    text = ""
                } else {
                    text.unicodeScalars.append(u)
                }
            }
            add(inline(text))
        }
        flush()
        return out
    }

    // MARK: Inline

    private static let embed = Pattern(image, needs: "!")
    private static let link = Pattern(#"(?<!\x{10F00A})\[((?:[^\[\]\n]|\[[^\[\]\n]*\])*)\]"#, needs: "[")
    private static let address = Pattern(
        "^(?i:" + WikiSyntax.schemes + #"|mailto:|file:|//|#|[\x{10F05C}\x{10F00A}]).+"#)
    private static let url = Pattern(
        #"(?<![\p{L}\p{Nd}"])(?:"# + WikiSyntax.schemes
            + #"|mailto:)[!#$%&'()*+,\-./0-9:;=?@A-Z\[\]_a-z~\x{10F05C}]*[#$%&(*+\-/0-9:=?@A-Z\[_a-z~\x{10F05C}]"#,
        needs: ":")
    private static let emoticon = Pattern(
        #"(?!(?<=&#?\w{1,8});)([\x{10F05C}\x{10F00A}])?("#
            + WikiSyntax.emoticons.map { NSRegularExpression.escapedPattern(for: $0.0) }.joined(separator: "|")
            + WikiSyntax.afterEmoticon)
    private static let dash = Pattern(#"(^|[ \t])(---?)([ \t]|$)"#, needs: "-")

    /// A phrase as Jira's own expression has it: its sign starts a word and ends one, or stands in braces.
    private static let phrases: [(whole: Pattern, close: Pattern)] = WikiSyntax.phrases.map { p in
        // Jira takes the escaped braces of {{C:\Users\}} for the sign's.
        let classes = Set(p.sign + p.close).reduce(into: [Character: String]()) {
            let code = String(WikiSyntax.escaped + UInt32($1.asciiValue!), radix: 16)
            $0[$1] = "{}".contains($1) ? "[\\\($1)\\x{\(code)}]" : "\\\($1)"
        }
        let open = p.sign.map { classes[$0]! }.joined()
        let close = p.close.map { classes[$0]! }.joined()
        let first = classes[p.sign.first!]!
        let ends =
            #"(?<![ \t\x{10F00A}\#(p.sign == "{{" ? "" : first)])(?:\#(close)(?!\#(WikiSyntax.word))|\{\#(close)\})"#
        return (
            Pattern(
                #"(?:(?<![\p{L}\p{Nd}\x{10F00A}])\#(open)|\{\#(open)\})((?!\#(first))[^ \t](?:(?!\#(close))"#
                    + #"[\p{L}\p{Nd}\p{Z}\p{S}\p{M}\p{P}\p{Co}]*?[^ \t])??)\#(ends)"#),
            Pattern(ends, needs: p.close.unicodeScalars.first)
        )
    }

    /// One line of inline markup. Each kind is read over the whole line in turn, as Jira does, so two marks may
    /// overlap. `linked`: a link's label, where Jira reads no other link.
    private mutating func inline(_ text: String, linked: Bool = false) -> [ADFNode] {
        let kept = tokens.count
        defer { tokens.removeSubrange(kept...) }
        var s = Self.prepared(text)
        s = Self.embed.replace(in: s) { $0[1]!.count < Self.shortestFile ? nil : token(Self.image($0)) }
        if !linked {
            var end = 0
            s = Self.link.replace(in: s) { m in
                guard !m[1]!.hasPrefix(" "), !m[1]!.unicodeScalars.contains(where: { isBlock($0) }) else { return nil }
                // After a link to an address, Jira reads no other up to the last bracket in the same word.
                guard m.result.range.location >= end, let nodes = link(m[1]!) else {
                    return m[1]!.isEmpty ? nil : WikiSyntax.standIn(Self.source(m[0]!))
                }
                if nodes.first?.type != "mention", !m[1]!.contains("#") {
                    let rest = m.text.substring(from: m.result.range.upperBound).prefix { !$0.isWhitespace }
                    if let bracket = rest.lastIndex(of: "]") {
                        end = m.result.range.upperBound + rest[...bracket].utf16.count
                    }
                }
                return token(nodes)
            }
            s = Self.url.replace(in: s) { m in
                token([Self.linked(m[0]!.hasPrefix("mailto:") ? String(m[0]!.dropFirst(7)) : m[0]!, to: m[0]!)])
            }
        }
        s = Self.emoticon.replace(in: s) { m in
            // A backslash before one leaves it as typed.
            if let slash = m[1] { return WikiSyntax.standIn((slash == WikiSyntax.lineBreak ? "\\" : "") + m[2]!) }
            let emoji = WikiSyntax.emoticons.first { $0.0 == m[2] }!.1
            return token([ADFNode(type: "emoji", attrs: ["text": .string(emoji), "wiki": .string(m[2]!)])])
        }
        for (k, phrase) in Self.phrases.enumerated() where phrase.close.first(in: s) != nil {
            let open = WikiSyntax.mark + UInt32(2 * k)
            s = phrase.whole.replace(in: s) {
                String(Unicode.Scalar(open)!) + $0[1]! + String(Unicode.Scalar(open + 1)!)
            }
        }
        s = Self.dash.replace(in: s) { $0[1]! + ($0[2] == "--" ? "–" : "—") + $0[3]! }
        return nodes(s)
    }

    /// The line's text and tokens, each with the marks open around it.
    private func nodes(_ s: String) -> [ADFNode] {
        var out: [ADFNode] = []
        var text = String.UnicodeScalarView()
        var open: [Int] = []
        func add(_ nodes: [ADFNode]) {
            out += nodes.map { node in open.reversed().reduce(node) { $0.marked(WikiSyntax.phrases[$1].mark) } }
        }
        func flush() {
            if !text.isEmpty { add([ADFNode(type: "text", text: Self.decoded(String(text)))]) }
            text = .init()
        }
        for u in s.unicodeScalars {
            switch u.value {
            case WikiSyntax.escaped + 10:
                flush()
                out.append(ADFNode(type: "hardBreak"))
            case _ where tokened(u) != nil:
                flush()
                add(tokened(u)!)
            case WikiSyntax.mark..<WikiSyntax.mark + UInt32(2 * WikiSyntax.phrases.count):
                flush()
                let k = Int(u.value - WikiSyntax.mark)
                if k % 2 == 0 { open.append(k / 2) } else { open.removeAll { $0 == k / 2 } }
            default: text.append(u)
            }
        }
        flush()
        return out
    }

    private static func image(_ m: Pattern.Match) -> [ADFNode] {
        let parts = m[1]!.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(source)
        if parts[0].contains("://") {
            let raw = ADFMark(type: "wiki", attrs: ["wiki": .string(source(m[0]!))])
            return [linked(parts[0], to: parts[0]).marked(raw)]
        }
        var attrs: [String: JSONValue] = ["type": .string("file"), "alt": .string(parts[0])]
        if parts.count > 1 { attrs["wiki"] = .string(parts[1]) }
        return [
            ADFNode(
                type: "mediaSingle", attrs: ["layout": .string("center")],
                content: [ADFNode(type: "media", attrs: attrs)])
        ]
    }

    private static func linked(_ text: String, to target: String) -> ADFNode {
        ADFNode(type: "text", text: decoded(text), marks: [mark(target)])
    }

    /// The link to `target`. Jira drops a single backslash from an address, but not from \\server\share.
    private static func mark(_ target: String, title: String? = nil) -> ADFMark {
        let href =
            target.hasPrefix(WikiSyntax.backslash) || target.hasPrefix(WikiSyntax.lineBreak)
            ? source(target)
            : target.replacingOccurrences(of: WikiSyntax.backslash, with: "")
                .replacingOccurrences(of: WikiSyntax.lineBreak, with: WikiSyntax.backslash)
        var attrs: [String: JSONValue] = ["href": .string(decoded(href))]
        attrs["title"] = title.map(JSONValue.string)
        return ADFMark(type: "link", attrs: attrs)
    }

    /// What stands in brackets: [address], [label|address], [label|address|title], [~username], [^file], [KEY-1].
    private mutating func link(_ content: String) -> [ADFNode]? {
        let parts = content.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let target = parts[parts.count == 1 ? 0 : 1].trimmingCharacters(in: .whitespaces)
        // Jira breaks no line inside a link: `\\` is two backslashes there.
        func plain(_ s: String) -> String {
            s.replacingOccurrences(of: WikiSyntax.lineBreak, with: WikiSyntax.backslash + WikiSyntax.backslash)
        }
        let label = parts.count > 1 && !parts[0].isEmpty ? plain(parts[0]) : nil
        if target.hasPrefix("~"), parts.count == 1 || label != nil, !target.contains(" "), target.count > 1 {
            let id = Self.source(target.dropFirst())
            return [ADFNode(type: "mention", attrs: ["id": .string(id), "text": .string("@" + id)])]
        }
        if target.hasPrefix("^"), parts.count < 3, target.count > 1 {
            let raw = ADFMark(type: "wiki", attrs: ["wiki": .string("[" + Self.source(content) + "]")])
            return [ADFNode(type: "text", text: Self.decoded(label ?? String(target.dropFirst())), marks: [raw])]
        }
        var mark = Self.mark(target, title: parts.count > 2 ? Self.decoded(parts[2]) : nil)
        var shown = plain(target)
        if Session.isKey(target) {
            mark = Self.mark("conductor://issue/" + target)
        } else if Self.address.first(in: target) == nil {
            return nil
        }
        for prefix in ["mailto:", "#"] where shown.hasPrefix(prefix) { shown.removeFirst(prefix.count) }
        let nodes = label.map { inline($0, linked: true) } ?? [ADFNode(type: "text", text: Self.decoded(shown))]
        return nodes.map { $0.marked(mark) }
    }

    // MARK: Characters

    private static let escapes = Pattern(#"(\\+)([^\\\n]?)"#, needs: "\\")
    private static let slashes = Pattern(#"\\+(?=(\S*?\\)?)"#, needs: "\\")

    /// Two backslashes break the line, unless another follows in the same word (or table cell): \\server\share stays
    /// as typed. So do three or more.
    private static func prepared(_ s: String) -> String {
        let escaped = escapes.replace(in: s) { m in
            guard m[1]!.count != 2, !m[2]!.isEmpty, WikiSyntax.escapable.contains(m[2]!) else { return nil }
            return (m[1]!.count == 1 ? "" : m[1]!) + WikiSyntax.standIn(m[2]!)
        }
        return slashes.replace(in: escaped) { m in
            m[0]!.count == 2 && m[1] == nil ? WikiSyntax.lineBreak : WikiSyntax.standIn(m[0]!)
        }
    }

    private static let entity = Pattern(#"&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z]+);"#, needs: "&")
    private static let entities = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}", "copy": "©", "reg": "®",
        "trade": "™", "hellip": "…", "ndash": "–", "mdash": "—", "bull": "•", "middot": "·", "laquo": "«",
        "raquo": "»", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "larr": "←", "rarr": "→", "uarr": "↑",
        "darr": "↓", "times": "×", "deg": "°", "euro": "€", "pound": "£", "sect": "§", "plusmn": "±", "le": "≤",
        "ge": "≥", "ne": "≠",
    ]

    /// Text with no markup left to read, as it shows: the characters for their stand-ins and for HTML's entities.
    private static func decoded(_ s: String) -> String {
        WikiSyntax.restored(
            entity.replace(in: s) { m in
                let name = m[1]!
                guard name.hasPrefix("#") else { return entities[name] }
                let hex = name.dropFirst().first?.lowercased() == "x"
                return UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10).flatMap(Unicode.Scalar.init)
                    .map(String.init)
            })
    }

    /// The markup `s` was prepared from.
    private static func source(_ s: some StringProtocol) -> String {
        s.unicodeScalars.reduce(into: "") {
            guard (WikiSyntax.escaped..<WikiSyntax.escaped + 0x80).contains($1.value) else {
                return $0.unicodeScalars.append($1)
            }
            let c = Unicode.Scalar($1.value - WikiSyntax.escaped)!
            $0 += c == "\n" ? "\\\\" : c == "\\" ? "\\" : "\\\(c)"
        }
    }
}

// MARK: - ADF → wiki markup

private enum WikiWriter {
    /// Where a line goes. `tight`: in a list item or a table cell, which a blank line would end.
    struct Place {
        var tight = false
        /// In a table cell or a link's label, where a pipe ends the text.
        var pipes = false
        var label = false
        /// A marker in front would make the line a heading, a list or a table.
        var start = true
        var lineBreak: String { tight ? " \\\\ " : "\n" }
    }

    // MARK: Blocks

    static func blocks(_ nodes: [ADFNode], _ place: Place = Place()) -> String {
        var out = ""
        var last: String?
        for n in nodes {
            guard let text = block(n, prefix: "", place) else { continue }
            if let last {
                out += !place.tight ? "\n\n" : last == "paragraph" && n.type == "paragraph" ? place.lineBreak : "\n"
            }
            out += text
            last = n.type
        }
        return out
    }

    /// A macro with its tags on lines of their own. Inside, blank lines part blocks again.
    private static func macro(_ name: String, _ params: String?, _ body: String) -> String {
        "{\(name)\(params.map { ":" + $0 } ?? "")}\n\(body)\n{\(name)}"
    }

    private static func block(_ n: ADFNode, prefix: String, _ place: Place) -> String? {
        let content = n.content ?? []
        switch n.type {
        case "paragraph":
            return n.attr("wiki") == "title" ? nil : inline(content, place)
        case "heading":
            return "h\(max(1, min(6, n.attrs?["level"]?.int ?? 1))). "
                + inline(content, Place(tight: true, pipes: place.pipes, start: false))
        case "bulletList", "orderedList", "taskList":
            let marker = prefix + (n.type == "orderedList" ? "#" : n.attr("wiki") ?? "*")
            let tight = Place(tight: true, pipes: place.pipes)
            let isList = { (c: ADFNode) in ["bulletList", "orderedList", "taskList"].contains(c.type) }
            return content.map { item in
                // A task's own tasks stand beside it in its list.
                if isList(item) { return block(item, prefix: marker, tight) ?? "" }
                if item.type == "taskItem" {
                    return marker + (item.attr("state") == "DONE" ? " \\[x\\] " : " \\[ \\] ")
                        + inline(item.content ?? [], Place(pipes: place.pipes))
                }
                let lead = (item.content ?? []).prefix { !isList($0) }
                var out = marker + " " + blocks(Array(lead), tight)
                for child in (item.content ?? []).dropFirst(lead.count) {
                    guard let text = block(child, prefix: isList(child) ? marker : "", tight) else { continue }
                    // Right after a list, text would be its last item's. A blank line ends the list; the next item
                    // starts another.
                    out += isList(child) ? "\n" + text : "\n\n" + text + "\n"
                }
                return out
            }.joined(separator: "\n")
        case "codeBlock":
            let text = n.plainText
            // A block read from {noformat} has that for its language, so each fence goes back as it came (CON-299).
            if n.attr("language") == "noformat" { return macro("noformat", n.attr("wiki"), text) }
            // Nothing escapes a tag in code, but the other fence shows it.
            if text.contains("{code}") { return macro("noformat", nil, text) }
            return macro("code", n.attr("wiki") ?? n.attr("language"), text)
        case "blockquote":
            if n.attr("wiki") == "bq", content.count == 1, content[0].type == "paragraph",
                !(content[0].content ?? []).contains(where: { $0.type == "hardBreak" })
            {
                return "bq. " + inline(content[0].content ?? [], Place(tight: true, pipes: place.pipes))
            }
            return macro("quote", nil, blocks(content))
        case "panel", "expand", "nestedExpand":
            let params = n.attr("wiki") ?? n.attr("title").map { "title=" + $0 }
            return macro("panel", params, blocks(content))
        case "rule":
            return "----"
        case "table":
            return content.map { row in
                (row.content ?? []).map { cell in
                    let text = blocks(cell.content ?? [], Place(tight: true, pipes: true))
                    return (cell.type == "tableHeader" ? "||" : "|") + (text.isEmpty ? " " : text)
                }.joined() + (row.content?.last?.type == "tableHeader" ? "||" : "|")
            }.joined(separator: "\n")
        case "mediaSingle", "mediaGroup":
            return inline(Array(content.map { [$0] }.joined(separator: [ADFNode(type: "text", text: " ")])), place)
        default:
            if content.contains(where: { !WikiSyntax.inlineTypes.contains($0.type) }) { return blocks(content, place) }
            return inline(content, place)
        }
    }

    // MARK: Inline

    private static func inline(_ nodes: [ADFNode], _ place: Place) -> String {
        var lines: [[ADFNode]] = [[]]
        for n in nodes {
            if n.type == "hardBreak" {
                lines.append([])
            } else if let text = n.text, text.contains("\n") {
                for (i, part) in text.components(separatedBy: "\n").enumerated() {
                    if i > 0 { lines.append([]) }
                    var piece = n
                    piece.text = part
                    lines[lines.count - 1].append(piece)
                }
            } else {
                lines[lines.count - 1].append(n)
            }
        }
        let texts = lines.map {
            WikiSyntax.restored(line($0, place), WikiSyntax.markup).trimmingCharacters(in: space)
        }
        // An empty line would end the paragraph.
        let filled = texts.drop(while: \.isEmpty).reversed().drop(while: \.isEmpty).reversed()
        var out = ""
        var empty = 0
        for (i, text) in filled.enumerated() {
            if text.isEmpty {
                empty += 1
                continue
            }
            if i > 0 { out += empty == 0 ? place.lineBreak : String(repeating: " \\\\", count: empty + 1) + " " }
            out += text
            empty = 0
        }
        return out
    }

    private static func sign(_ s: String) -> String { WikiSyntax.standIn(s, WikiSyntax.markup) }
    private static func entity(_ u: Unicode.Scalar) -> String { sign("&#\(u.value);") }
    private static let space = CharacterSet(charactersIn: " ")

    /// A run of text or markup with the marks that have a sign, by their place in `phrases`.
    private struct Piece {
        var text: String
        var marks: [Int] = []
    }

    /// One line of markup with its signs as stand-ins; what was typed is escaped where Jira would read it as markup.
    private static func line(_ nodes: [ADFNode], _ place: Place) -> String {
        var out = ""
        var gap = ""
        var open: [Int] = []
        for piece in pieces(nodes[...], place).filter({ !$0.text.isEmpty }) + [Piece(text: "")] {
            let core = piece.text.trimmingCharacters(in: space)
            let closing = open.filter { !piece.marks.contains($0) }.reversed()
            open.removeAll { !piece.marks.contains($0) }
            // No mark opens or closes beside a space, so those go outside. Beside a letter its sign goes in braces.
            let opening = core.isEmpty ? [] : piece.marks.filter { !open.contains($0) }.sorted()
            let lead = piece.text.prefix { $0 == " " }
            for (i, k) in closing.enumerated() {
                let joins =
                    i == closing.count - 1 && gap.isEmpty && lead.isEmpty && opening.isEmpty
                    && WikiSyntax.isWord(core.unicodeScalars.first)
                out += sign(joins ? "{\(WikiSyntax.phrases[k].close)}" : WikiSyntax.phrases[k].close)
            }
            gap += lead
            if core.isEmpty, !piece.text.isEmpty { continue }
            out += gap
            for (i, k) in opening.enumerated() {
                let joins = i == 0 && WikiSyntax.isWord(out.unicodeScalars.last)
                out += sign(joins ? "{\(WikiSyntax.phrases[k].sign)}" : WikiSyntax.phrases[k].sign)
            }
            // Jira reads no second link in a word, but one in a macro of its own.
            let second =
                core.hasPrefix(sign("["))
                && out.unicodeScalars.reversed().prefix { $0 != " " }.contains(where: { sign("]") == String($0) })
            out += second ? sign("{color}") + core + sign("{color}") : core
            open += opening
            gap = String(piece.text.reversed().prefix { $0 == " " })
        }
        return escape(out, place)
    }

    /// The nodes as pieces. A colour holds the links in it, a link the rest, and the marks all of it has go outside.
    private static func pieces(_ nodes: ArraySlice<ADFNode>, _ place: Place) -> [Piece] {
        var out: [Piece] = []
        var i = nodes.startIndex
        while i < nodes.endIndex {
            let node = nodes[i]
            // What stands for markup of its own has that inside.
            let marks = (node.marks ?? []).prefix { $0.type != "wiki" }
            guard
                let outer = marks.first(where: { $0.type == "textColor" }) ?? marks.first(where: { $0.type == "link" })
            else {
                out.append(piece(node, place))
                i += 1
                continue
            }
            let end = nodes[i...].firstIndex { $0.marks?.contains(outer) != true } ?? nodes.endIndex
            let group = nodes[i..<end]
            // What all of it has goes outside, where that holds it already or runs on. Monospace stays inside: a brace
            // after its own would hide the tag.
            let before = i > nodes.startIndex ? signs(nodes[i - 1]) : []
            let after = end < nodes.endIndex ? signs(nodes[end]) : []
            let outside = signs(ADFNode(type: "text", marks: Array(marks.prefix { $0 != outer })))
            let shared = signs(node).dropLast(signs(node).last == WikiSyntax.phrases.count - 1 ? 1 : 0).filter { k in
                (outside + before + after).contains(k) && group.allSatisfy { signs($0).contains(k) }
            }
            let inner = group.map { n in
                var n = n
                n.marks?.removeAll { m in m == outer || shared.contains { WikiSyntax.phrases[$0].mark == m } }
                return n
            }
            var within = place
            within.start = false
            within.label = place.label || outer.type == "link"
            let whole = line(inner, within)
            var text = whole.trimmingCharacters(in: space)
            guard !text.isEmpty else {
                out.append(Piece(text: whole, marks: shared))
                i = end
                continue
            }
            if outer.type == "textColor" {
                if let c = outer.attrs?["wiki"]?.string ?? outer.attrs?["color"]?.string {
                    // The tag would take in a brace after it, and is none after a dollar sign.
                    if text.hasPrefix("}") { text = entity("}") + text.dropFirst() }
                    if text.hasSuffix("$") { text = text.dropLast() + entity("$") }
                    text = sign("{color:\(c)}" + text + "{color}")
                }
            } else {
                let href = outer.attrs?["href"]?.string ?? ""
                let issue = href.hasPrefix("conductor://issue/") ? String(href.dropFirst(18)) : nil
                let title = outer.attrs?["title"]?.string
                let address = target(issue ?? href)
                // Without a label Jira shows the address as it is written, entities and all.
                let bare = title == nil && group.count == 1 && inner[0].marks?.isEmpty != false
                let label = bare && sign(node.text ?? "") == address ? "" : text + "|"
                text = sign("[" + label + address + (title.map { "|" + $0 } ?? "") + "]")
            }
            // Jira reads no link that starts with a space.
            let spaces = (whole.prefix { $0 == " " }, whole.reversed().prefix { $0 == " " })
            out.append(Piece(text: spaces.0 + text + String(spaces.1), marks: shared))
            i = end
        }
        return out
    }

    private static func signs(_ n: ADFNode) -> [Int] {
        WikiSyntax.phrases.indices.filter { n.marks?.contains(WikiSyntax.phrases[$0].mark) == true }
    }

    /// An address inside a link's brackets.
    private static func target(_ href: String) -> String {
        let share = href.hasPrefix("\\\\")
        return entities.replace(in: href) { _ in entity("&") }.unicodeScalars.reduce(into: "") {
            $0 += "[]{}|\n".unicodeScalars.contains($1) || $1 == "\\" && !share ? entity($1) : sign(String($1))
        }
    }

    /// Jira marks no text with one of these in it: "½", or the joiner in an emoji of a family.
    private static let unmarkable: Set<Unicode.GeneralCategory> = [
        .otherNumber, .letterNumber, .format, .control, .privateUse, .unassigned,
    ]

    private static func piece(_ n: ADFNode, _ place: Place) -> Piece {
        let marks = signs(n)
        var text: String
        switch n.type {
        case "text":
            if let raw = n.marks?.first(where: { $0.type == "wiki" })?.attrs?["wiki"]?.string {
                return Piece(text: sign(raw), marks: marks)
            }
            text = ""
            let own = Set(marks.flatMap { (WikiSyntax.phrases[$0].sign + WikiSyntax.phrases[$0].close).unicodeScalars })
            for u in (n.text ?? "").unicodeScalars {
                switch u {
                case "\\": text += WikiSyntax.backslash
                case "{", "}": text += own.contains(u) ? entity(u) : String(u)
                case _ where own.contains(u): text += sign("\\\(u)")
                case "\t": text += " "
                case _ where !marks.isEmpty && unmarkable.contains(u.properties.generalCategory): text += entity(u)
                default: text.unicodeScalars.append(u)
                }
            }
        case "mention": text = sign("[~\(n.attr("id") ?? "")]")
        case "media", "mediaInline":
            text = n.attr("alt").map { sign("!\($0)\(n.attr("wiki").map { "|" + $0 } ?? "")!") } ?? ""
        case "inlineCard":
            let link = ADFMark(type: "link", attrs: ["href": .string(n.attr("url") ?? "")])
            return pieces([ADFNode(type: "text", text: n.attr("url") ?? "", marks: [link])], place)[0]
        case "emoji": text = n.attr("wiki").map { sign($0) } ?? n.plainText
        case "inlineExtension": text = sign(n.attr("wiki") ?? "")
        case "status", "date": text = n.plainText
        default: text = sign(line(n.content ?? [], place))
        }
        return Piece(text: text, marks: marks)
    }

    // MARK: Escapes

    private static let entities = Pattern(#"&(?=#?\w+;)"#, needs: "&")
    private static let addresses = Pattern(
        #"(?<![\p{L}\p{Nd}"])((?:https?|ftps?|irc|nntp|news|file)(?=://)|mailto):([!#$%&'()*+,\-./0-9:;=?@A-Z\[\]_a-z~]*"#
            + #"[#$%&(*+\-/0-9:=?@A-Z\[_a-z~])(?:(?=([\]).,']*(?:$|[ "<>}`\x{10E07D}]|[^\p{ASCII}\p{Co}])))|)"#,
        needs: ":")
    /// Signs that could open a phrase, with one further on that could close it.
    private static let opening: [Pattern] = WikiSyntax.phrases.dropLast().map { p in
        let c = "\\" + p.sign.prefix(1)
        let run =
            p.sign.count == 2
            ? "\(c){2,}+" : "(?:(?<!\(WikiSyntax.word))\(c)|(?<=\(WikiSyntax.key))\(c)|\(c){2,})(?!\(c))"
        return Pattern(
            "(?<!\(c))\(run)(?=[^ ])(?=.*?[^ ]\(either(p.sign.first!)))", needs: p.sign.unicodeScalars.first)
    }
    /// A sign as typed or as the writer's own.
    private static func either(_ c: Character) -> String {
        let real = String(WikiSyntax.markup + UInt32(c.asciiValue!), radix: 16)
        return "[" + NSRegularExpression.escapedPattern(for: String(c)).replacingOccurrences(of: "-", with: "\\-")
            + "\\x{\(real)}]"
    }
    private static let images = Pattern(
        #"(?:(?<![\p{L}\p{Nd}])|(?<="# + WikiSyntax.key + "))!(?=[^ ].*!)", needs: "!")
    private static let braces = Pattern(#"\{+"#, needs: "{")
    /// The signs in one may be the writer's: "(" before bold text that starts with "b)".
    private static let emoticons = Pattern(
        "(?:"
            + WikiSyntax.emoticons.map { e, _ in
                e.map { "*-+?".contains($0) ? either($0) : NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined()
            }.joined(separator: "|") + WikiSyntax.afterEmoticon)
    private static let dashes = Pattern(#"(?<![^ \t])-(?=--?(?![^ \t]))"#, needs: "-")
    /// Jira takes "${" for no macro's start.
    private static let dollars = Pattern(#"\$(?=\x{10E07B})"#, needs: "$")
    private static let heads = Pattern(#"^( *(?:h[1-6]|bq))\."#, needs: ".")
    /// The writer's own "*" or "-" before typed ones makes a list of them too.
    private static let starts = Pattern(#"^( *[\x{10E02A}\x{10E02D}]*)(?=[*#-]+ +[^ ]|-{4,5} *$|\|)"#)

    /// What was typed, escaped where Jira would read it as markup: with a backslash where that works, else as the
    /// character's HTML entity, which Jira shows and never reads as a sign.
    private static func escape(_ line: String, _ place: Place) -> String {
        var s = entities.replace(in: line) { _ in entity("&") }
        if !place.label {
            s = addresses.replace(in: s) { m in
                // Jira links an address in text and reads no marks in it, unless signs run into it or it follows one.
                let before = m.text.substring(to: m.result.range.location).unicodeScalars.last
                let linked =
                    before.map {
                        $0.value < WikiSyntax.token && !"[|".unicodeScalars.contains($0) || sign("{") == "\($0)"
                    }
                    ?? !place.pipes
                return m[1] != "mailto" && m[3] != nil && linked ? sign(m[0]!) : m[1]! + entity(":") + m[2]!
            }
        }
        for p in opening { s = p.replace(in: s) { m in sign(m[0]!.map { "\\\($0)" }.joined()) } }
        // In a label Jira pairs up even an escaped one with the next.
        s = images.replace(in: s) { _ in place.label ? entity("!") : sign("\\!") }
        s = braces.replace(in: s) { m in
            sign("\\{") + String(repeating: entity("{"), count: m[0]!.count - 1)
        }
        s = s.replacingOccurrences(of: "[", with: sign("\\["))
        if place.label { s = s.replacingOccurrences(of: "]", with: sign("\\]")) }
        if place.label || place.pipes { s = s.replacingOccurrences(of: "|", with: entity("|")) }
        s = emoticons.replace(in: s) { sign("\\" + WikiSyntax.restored($0[0]!, WikiSyntax.markup)) }
        s = dashes.replace(in: s) { _ in sign("\\-") }
        s = dollars.replace(in: s) { _ in entity("$") }
        guard place.start else { return s }
        s = heads.replace(in: s) { $0[1]! + entity(".") }
        return starts.replace(in: s) { $0[1]! + sign("\\") }
    }

    /// Markup ready to send: each `backslash` as it is where Jira shows it so, and as `&#92;` where it would escape
    /// what follows or break the line.
    static func settled(_ markup: String) -> String {
        markup.replacing(/\u{10F05C}+/) { m in
            let next = markup[m.range.upperBound...]
            let stands =
                m.0.count == 2
                ? next.prefixMatch(of: /[\w.\-]+\u{10F05C}[\p{L}\p{N}]/) != nil
                : next.first.map { $0 != "\\" && !WikiSyntax.escapable.contains($0) } ?? true
            return String(repeating: stands ? "\\" : "&#92;", count: m.0.count)
        }
    }
}
