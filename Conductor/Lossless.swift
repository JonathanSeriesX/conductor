import Foundation

// Saving an edit without touching the rest of the document. The editor shows Markdown, which cannot hold all that Jira
// keeps: a panel, a picture, a table's widths, a colour. So the text is never turned into a whole new document. Each
// block of the original is read back from its own Markdown, as the editor got it; a block of the edited text that
// equals one of those is the original block, and a changed one takes only what changed (CON-527).

/// An edit of a description or a comment Jira already has.
struct DocumentEdit: Sendable {
    /// What the editor opened with.
    let base: ADFNode
    /// `base` with the edit in it.
    let edited: ADFNode
    /// Jira's copy with the change the user has been told of: where that is to the same part, the edit goes over it.
    var over: ADFNode?

    /// Jira's copy by now, nil for none, with the edit in it.
    func merged(into current: ADFNode?) throws -> ADFNode {
        let (base, edited, over) = (base.asSent, edited.asSent, over?.asSent)
        func named(_ n: ADFNode) -> ADFNode { over.map(n.named(as: base).named) ?? n.named(as: base) }
        let current = named(current ?? .empty)
        guard current != base else { return current.with(edited.content ?? []).document }
        let mineWins = over.map(named) == current
        guard
            let content = ThreeWay(mineWins: mineWins)
                .merge(base.content ?? [], edited.content ?? [], current.content ?? [])
        else { throw EditConflict(current: current) }
        let (merged, lost) = current.with(content)
        // What the editor saw the edit do to the markup it opened with, it does not do to this.
        if lost, !mineWins, !base.with(edited.content ?? []).lost { throw EditConflict(current: current) }
        return merged
    }
}

/// Jira's copy got a change to the very part the edit is in.
struct EditConflict: LocalizedError {
    let current: ADFNode
    /// The title of the alert that says it.
    var title: String { String(localized: "Changed in Jira") }
    var errorDescription: String? {
        String(
            localized:
                "This part was changed in Jira while you were editing it. Your text is still in the editor: saving it again replaces that part of Jira's version."
        )
    }
}

/// What the editor of a description or a comment opened with, and what it has to say before it saves.
struct EditSession {
    /// Nil in a draft from before drafts kept it.
    var base: ADFNode?
    /// The text whose save would lose something, once the user has been told.
    private(set) var lossy: String?
    /// Jira's copy, `now`, got a change to the same part.
    private(set) var isConflict = false

    init(base: ADFNode? = nil) { self.base = base }

    private func edit(_ text: String, _ mentions: [String: String], _ now: ADFNode?) -> (DocumentEdit, lost: Bool) {
        let base = base ?? now ?? .empty
        let (edited, lost) = base.editing(markdown: text, mentions: mentions)
        return (DocumentEdit(base: base, edited: edited), lost)
    }

    /// The edit to save, or nil to hold it back and say first what it loses. `now`: Jira's copy on the page.
    mutating func save(_ text: String, mentions: [String: String], over now: ADFNode?) -> DocumentEdit? {
        var (edit, lost) = edit(text, mentions, now)
        if lost, lossy != text {
            lossy = text
            return nil
        }
        if isConflict { edit.over = now ?? .empty }
        return edit
    }

    /// Looks for a conflict, as the page gets another copy or the editor comes back from a draft.
    mutating func check(_ text: String, mentions: [String: String], with now: ADFNode?) {
        isConflict =
            base != nil && base != now && (try? edit(text, mentions, now).0.merged(into: now)) == nil
    }
}

extension ADFNode {
    /// The document as the editor shows it: what Markdown has no words for stands there as a short text, "(image: a.png)".
    func editorMarkdown(mentions: inout [String: String]) -> String {
        StandIns(self).shown(self).markdown(mentions: &mentions)
    }

    static let empty = ADFNode(type: "doc", version: 1, content: [])

    /// A copy for a new issue on Cloud, which refuses one that names another issue's files: each is there as its stand-in.
    var withoutFiles: ADFNode { StandIns(self).withoutFiles(self) }

    /// The document with the edit that made `markdown` of its `editorMarkdown`. `lost`: a block or a stand-in was
    /// edited so that only its text is left, and it held more than Markdown does.
    func editing(markdown: String, mentions: [String: String]) -> (document: ADFNode, lost: Bool) {
        var merger = DocumentMerger(names: StandIns(self), mentions: mentions)
        let old = content ?? []
        let texts = old.map { merger.markdown([$0]) }
        guard markdown != merger.markdown(old) else { return (self, false) }
        func read(_ text: some StringProtocol) -> [ADFNode] {
            ADFNode.document(markdown: String(text), mentions: mentions).content ?? []
        }
        // Only the blocks around the edit are read. One more on each side, as a list can take in what follows it.
        var (from, to, edited) = (0, old.count, markdown[...])
        while from < to, edited.hasPrefix(texts[from] + "\n\n") {
            edited = edited.dropFirst(texts[from].count + 2)
            from += 1
        }
        repeat {
            guard from > 0 else { break }
            from -= 1
            edited = markdown[markdown.index(edited.startIndex, offsetBy: -texts[from].count - 2)...]
        } while texts[from].isEmpty
        let rest = edited
        while to > from, edited.hasSuffix("\n\n" + texts[to - 1]) {
            edited = edited.dropLast(texts[to - 1].count + 2)
            to -= 1
        }
        repeat {
            guard to < old.count else { break }
            to += 1
            edited = rest[..<markdown.index(edited.endIndex, offsetBy: texts[to - 1].count + 2)]
        } while texts[to - 1].isEmpty
        var new = read(edited)
        // A code block left open takes in all that follows.
        if to < old.count, new.suffix(1).map(\.bare) != read(texts[to - 1]).suffix(1).map(\.bare) {
            to = old.count
            new = read(rest)
        }
        if !new.isEmpty || from > 0 || to < old.count {
            new = merger.merge(Array(old[from..<to]), as: texts[from..<to].map(read), new)
        }
        let (document, lost) = with(old[..<from] + new + old[to...])
        return (document, merger.lost || lost)
    }

    /// The document with other blocks. Server's has its markup rewritten where the blocks differ, and only there.
    /// `lost`: that took more than the edit, or does not read as it.
    fileprivate func with(_ blocks: [ADFNode]) -> (document: ADFNode, lost: Bool) {
        var node = self
        node.content = blocks
        guard let wiki = attr("wiki") else { return (node, false) }
        var rewriter = WikiRewriter(names: mentionNames(and: blocks))
        node.attrs?["wiki"] = .string(rewriter.rewrite(wiki, as: blocks))
        return (node, rewriter.lost || !node.isAsWritten)
    }

    /// Whether the markup for Server, if any, reads as the document: it has no place for some blocks in others.
    private var isAsWritten: Bool {
        guard let wiki = attr("wiki") else { return true }
        return WikiRewriter(names: mentionNames(and: [])).read(WikiRewriter.lines(wiki)).map(\.bare)
            == (content ?? []).map(\.bare)
    }

    /// The document less what this app put in it: see `namingFiles`. Cloud knows no markup either.
    var asSent: ADFNode {
        var n = self
        if let attrs, attrs[Self.givenName] != nil {
            n.attrs?["alt"] = nil
            n.attrs?[Self.givenName] = nil
        }
        n.content = content?.map(\.asSent)
        return n
    }

    /// A copy to compare: without the ids that Jira and the Markdown reader give anew each time, and without the spaces at
    /// either end of a paragraph, which neither Markdown nor markup keeps.
    fileprivate var bare: ADFNode {
        var n = self
        if attrs != nil {
            n.attrs?["localId"] = nil
            if n.attrs?.isEmpty == true { n.attrs = nil }
        }
        if marks?.isEmpty == true { n.marks = nil }
        n.content = content?.isEmpty == true ? nil : content?.map(\.bare)
        if type == "paragraph" || type == "heading", let last = n.content?.indices.last {
            n.content?[0].text?.trimPrefix(while: \.isWhitespace)
            while n.content?[last].text?.last?.isWhitespace == true { n.content?[last].text?.removeLast() }
            n.content?.removeAll { $0.text == "" }
        }
        return n
    }

    /// People as `other` names them: Server's markup has only their usernames.
    fileprivate func named(as other: ADFNode) -> ADFNode { namingMentions(other.mentionNames(and: [])) }

    private func mentionNames(and blocks: [ADFNode]) -> [String: String] {
        var names: [String: String] = [:]
        func visit(_ n: ADFNode) {
            if n.type == "mention", let id = n.attr("id"), let text = n.attr("text"), text.hasPrefix("@") {
                names[id] = String(text.dropFirst())
            }
            n.content?.forEach(visit)
        }
        visit(self)
        blocks.forEach(visit)
        return names
    }

    /// Blocks that hold inline nodes alone.
    fileprivate var isTextBlock: Bool {
        ["paragraph", "heading", "codeBlock", "taskItem", "decisionItem"].contains(type)
    }
}

// MARK: - Stand-ins

/// The texts that stand in the editor for what Markdown has no words for. Two pictures of one name get a number.
private struct StandIns {
    private var texts: [ADFNode: String] = [:]
    private var nodes: [String: ADFNode] = [:]

    init(_ document: ADFNode) { add(document) }

    private mutating func add(_ n: ADFNode) {
        guard Self.isOpaque(n) else {
            n.content?.forEach { add($0) }
            return
        }
        guard texts[n] == nil else { return }
        let text = Self.text(n)
        var unique = text
        var count = 1
        while nodes[unique] != nil, text.hasSuffix(")") {
            count += 1
            unique = "\(text.dropLast()), \(count))"
        }
        (texts[n], nodes[unique]) = (unique, n)
    }

    /// Nodes that go out whole or not at all.
    static func isOpaque(_ n: ADFNode) -> Bool {
        switch n.type {
        case "mediaSingle", "mediaGroup", "media", "mediaInline", "blockCard", "embedCard", "inlineExtension",
            "placeholder":
            true
        case "text", "hardBreak", "mention", "emoji", "status", "date", "inlineCard", "rule", "doc", "paragraph",
            "heading", "codeBlock", "blockquote", "bulletList", "orderedList", "listItem", "taskList", "taskItem",
            "decisionList", "decisionItem", "table", "tableRow", "tableCell", "tableHeader", "panel", "expand",
            "nestedExpand", "layoutSection", "layoutColumn":
            false
        default: n.content?.isEmpty != false
        }
    }

    private static func text(_ n: ADFNode) -> String {
        func file(_ m: ADFNode) -> String {
            "(\(m.attr("type") == "file" && m.type == "mediaInline" ? "file" : "image"): \(m.attr("alt") ?? "attachment"))"
        }
        switch n.type {
        case "media", "mediaInline": return file(n)
        case "mediaSingle", "mediaGroup":
            return (n.content ?? []).filter { $0.type == "media" }.map(file).joined(separator: " ")
        case "blockCard", "embedCard": return n.attr("url") ?? "(card)"
        case "placeholder": return "(placeholder: \(n.attr("text") ?? ""))"
        default:
            let name = [n.attr("text"), n.attr("extensionKey"), n.attr("wiki")].compactMap { $0 }.first { !$0.isEmpty }
            return "(\(name.map { "extension: " + $0 } ?? n.type))"
        }
    }

    /// An inline node as text, nil for those the Markdown writer has signs for.
    func text(inline n: ADFNode) -> String? {
        if let text = Self.isOpaque(n) ? texts[n] ?? Self.text(n) : nil { return text }
        return ["emoji", "status", "date", "inlineCard"].contains(n.type) ? n.plainText : nil
    }

    /// `n` with its stand-ins in place. Each node keeps its place among its siblings.
    func shown(_ n: ADFNode) -> ADFNode {
        if Self.isOpaque(n) { return ADFNode(type: "paragraph", content: [inline(n)]) }
        var shown = n
        shown.content = n.content?.map(n.isTextBlock ? inline : self.shown)
        return shown
    }

    func withoutFiles(_ n: ADFNode) -> ADFNode {
        func isFile(_ n: ADFNode) -> Bool {
            n.type.hasPrefix("media") && (n.attr("type") == "file" || (n.content ?? []).contains(where: isFile))
        }
        if isFile(n) { return n.type == "mediaInline" ? inline(n) : shown(n) }
        var copy = n
        copy.content = n.content?.map(withoutFiles)
        return copy
    }

    private func inline(_ n: ADFNode) -> ADFNode {
        guard let text = text(inline: n) else { return n }
        let link =
            n.type.hasSuffix("Card") ? n.attr("url").map { ADFMark(type: "link", attrs: ["href": .string($0)]) } : nil
        return ADFNode(type: "text", text: text, marks: link.map { [$0] })
    }

    /// A new block with the nodes back that its text has the stand-ins of: one moved into a list, or copied.
    func restored(_ n: ADFNode) -> ADFNode {
        guard !nodes.isEmpty else { return n }
        if n.type == "paragraph", let whole = nodes[n.plainText], !Self.isInline(whole) { return whole }
        var node = n
        node.content = n.content?.flatMap { child -> [ADFNode] in
            guard n.isTextBlock, n.type != "codeBlock" else { return [restored(child)] }
            guard let text = child.text, text.contains("("),
                let (found, range) = nodes.lazy.filter({ Self.isInline($0.value) })
                    .compactMap({ stand in text.range(of: stand.key).map { (stand.value, $0) } }).first
            else { return [child] }
            var (before, after) = (child, child)
            (before.text, after.text) = (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
            return [before, found, after].filter { $0.text != "" }
        }
        return node
    }

    private static func isInline(_ n: ADFNode) -> Bool {
        ["mediaInline", "inlineExtension", "placeholder"].contains(n.type)
    }
}

// MARK: - Sequences

/// Which elements of `a` are still in `b`, in order, by index (Myers' difference). Past a thousand differences only the
/// equal start and end count.
private func matches<T: Hashable>(_ a: [T], _ b: [T]) -> [(Int, Int)] {
    var start = 0
    var (endA, endB) = (a.count, b.count)
    while start < endA, start < endB, a[start] == b[start] { start += 1 }
    while endA > start, endB > start, a[endA - 1] == b[endB - 1] { (endA, endB) = (endA - 1, endB - 1) }
    var middle: [(Int, Int)] = []
    let (n, m) = (endA - start, endB - start)
    if n > 0, m > 0 {
        var ids: [T: Int] = [:]
        func id(_ x: T) -> Int {
            if let known = ids[x] { return known }
            ids[x] = ids.count
            return ids.count - 1
        }
        let (x, y) = (a[start..<endA].map(id), b[start..<endB].map(id))
        let limit = min(n + m, 1000)
        var reach = [Int](repeating: 0, count: 2 * limit + 3)  // how far into `a`, by diagonal from -limit - 1
        func from(_ reach: [Int], _ d: Int, _ k: Int) -> Int {
            let at = k + limit + 1
            return k == -d || (k != d && reach[at - 1] < reach[at + 1]) ? k + 1 : k - 1
        }
        var trace: [[Int]] = []
        search: for d in 0...limit {
            trace.append(reach)
            for k in stride(from: -d, through: d, by: 2) {
                let last = from(reach, d, k)
                var i = reach[last + limit + 1] + (last < k ? 1 : 0)
                while i < n, i - k < m, x[i] == y[i - k] { i += 1 }
                reach[k + limit + 1] = i
                guard i >= n, i - k >= m else { continue }
                var j = m
                i = n
                for d in stride(from: d, through: 0, by: -1) {
                    let last = from(trace[d], d, i - j)
                    let stop = trace[d][last + limit + 1]
                    while i > stop, j > stop - last {
                        (i, j) = (i - 1, j - 1)
                        middle.append((i + start, j + start))
                    }
                    (i, j) = (stop, stop - last)
                }
                break search
            }
        }
    }
    return (0..<start).map { ($0, $0) } + middle.reversed() + (0..<(a.count - endA)).map { (endA + $0, endB + $0) }
}

/// What became of a run of blocks, each of which reads as one or more.
private enum Slot {
    case same(Int)
    case changed(Int, Range<Int>)
    case new(Int)
}

/// `new` in the terms of the blocks that read as `old`. A block that moved is still the same.
private func slots(_ old: [[ADFNode]], _ new: [ADFNode]) -> [Slot] {
    let owners = old.indices.flatMap { i in old[i].map { _ in i } }
    let (a, b) = (old.joined().map(\.bare), new.map(\.bare))
    var sources = [Int?](repeating: nil, count: b.count)
    var exact = [Bool](repeating: false, count: b.count)
    var free = Set(a.indices)
    let kept = matches(a, b)
    for (i, j) in kept {
        (sources[j], exact[j]) = (i, true)
        free.remove(i)
    }
    var moved = Set<Int>()
    let spare = Dictionary(grouping: free.sorted().filter { old[owners[$0]].count == 1 }) { a[$0] }
    for j in b.indices where sources[j] == nil {
        guard let i = spare[b[j]]?.first(where: free.contains) else { continue }
        (sources[j], exact[j]) = (i, true)
        moved.insert(j)
        free.remove(i)
    }
    // What is left between two blocks that stayed: each changed block goes to the one it is most like.
    var (fromA, fromB) = (0, 0)
    for (i, j) in kept + [(a.count, b.count)] {
        let gone = (fromA..<i).filter(free.contains)
        let came = (fromB..<j).filter { sources[$0] == nil }
        for (i, j) in likeliest(a, gone, b, came) { sources[j] = i }
        (fromA, fromB) = (i + 1, j + 1)
    }
    var out: [Slot] = []
    var j = 0
    while j < b.count {
        guard let i = sources[j] else {
            out.append(.new(j))
            j += 1
            continue
        }
        let owner = owners[i]
        guard !moved.contains(j), old[owner].count > 1 else {
            out.append(exact[j] ? .same(owner) : .changed(owner, j..<j + 1))
            j += 1
            continue
        }
        let end = b.indices.last { !moved.contains($0) && sources[$0].map { owners[$0] } == owner }! + 1
        out.append(Array(b[j..<end]) == old[owner].map(\.bare) ? .same(owner) : .changed(owner, j..<end))
        j = end
    }
    return out
}

/// Pairs of the blocks `gone` and `came`, in order, that are most alike.
private func likeliest(_ a: [ADFNode], _ gone: [Int], _ b: [ADFNode], _ came: [Int]) -> [(Int, Int)] {
    let kinds = [["paragraph", "heading"], ["bulletList", "orderedList", "taskList"], ["tableHeader", "tableCell"]]
    func fits(_ i: Int, _ j: Int) -> Bool {
        a[i].type == b[j].type || kinds.contains { $0.contains(a[i].type) && $0.contains(b[j].type) }
    }
    // ponytail: in order where there are too many to compare each with each
    guard gone.count * came.count <= 10_000 else { return zip(gone, came).filter { fits($0.0, $0.1) } }
    func words(_ n: ADFNode) -> [Substring: Int] {
        Dictionary(n.plainText.split { !$0.isLetter && !$0.isNumber }.map { ($0, 1) }, uniquingKeysWith: +)
    }
    let (x, y) = (gone.map { words(a[$0]) }, came.map { words(b[$0]) })
    let sizes = (x.map { $0.values.reduce(0, +) }, y.map { $0.values.reduce(0, +) })
    var best = [[Double]](repeating: [Double](repeating: 0, count: came.count + 1), count: gone.count + 1)
    var score = best
    for i in gone.indices.reversed() {
        for j in came.indices.reversed() {
            if fits(gone[i], came[j]) {
                let common = x[i].reduce(0) { $0 + min($1.value, y[j][$1.key] ?? 0) }
                score[i][j] = 0.01 + Double(2 * common) / Double(max(1, sizes.0[i] + sizes.1[j]))
            }
            best[i][j] = max(best[i + 1][j], best[i][j + 1], best[i + 1][j + 1] + score[i][j])
        }
    }
    var out: [(Int, Int)] = []
    var (i, j) = (0, 0)
    while i < gone.count, j < came.count {
        if score[i][j] > 0, best[i][j] == best[i + 1][j + 1] + score[i][j] {
            out.append((gone[i], came[j]))
            (i, j) = (i + 1, j + 1)
        } else if best[i][j] == best[i + 1][j] {
            i += 1
        } else {
            j += 1
        }
    }
    return out
}

// MARK: - Merging an edit

private struct DocumentMerger {
    let names: StandIns
    let mentions: [String: String]
    var lost = false

    func markdown(_ blocks: [ADFNode]) -> String {
        var found: [String: String] = [:]
        return names.shown(ADFNode(type: "doc", content: blocks)).markdown(mentions: &found)
    }

    /// The blocks the editor makes of these when nothing is typed.
    func read(_ blocks: [ADFNode]) -> [ADFNode] {
        ADFNode.document(markdown: markdown(blocks), mentions: mentions).content ?? []
    }

    /// `blocks`, of which the editor makes `read`, with the edit that made `new` of them all.
    mutating func merge(_ blocks: [ADFNode], as read: [[ADFNode]], _ new: [ADFNode]) -> [ADFNode] {
        var out: [(owner: Int?, nodes: [ADFNode])] = []
        for slot in slots(read, new) {
            switch slot {
            case .same(let i): out.append((i, [blocks[i]]))
            case .changed(let i, let range):
                out.append((i, merge(blocks[i], as: read[i], Array(new[range]))))
            case .new(let j): out.append((nil, [names.restored(new[j])]))
            }
        }
        // An empty line has no Markdown, so no edit shows what became of it: it goes where its neighbour goes.
        for i in blocks.indices where read[i].isEmpty {
            if i == 0 || out.contains(where: { $0.owner == i - 1 }) {
                out.insert((i, [blocks[i]]), at: (out.firstIndex { $0.owner == i - 1 } ?? -1) + 1)
            } else if let next = blocks.indices[i...].first(where: { !read[$0].isEmpty }),
                let at = out.firstIndex(where: { $0.owner == next })
            {
                out.insert((i, [blocks[i]]), at: at)
            }
        }
        return out.flatMap(\.nodes)
    }

    /// One block with the edit that made `new` of what it reads as. Whatever comes of it has to look in the editor as
    /// `new` does; where nothing else does, `new` takes its place.
    private mutating func merge(_ block: ADFNode, as read: [ADFNode], _ new: [ADFNode]) -> [ADFNode] {
        let (wanted, before) = (markdown(new), lost)
        func fits(_ blocks: [ADFNode]) -> Bool {
            markdown(blocks) == wanted || self.read(blocks).map(\.bare) == new.map(\.bare)
        }
        if read.map(Self.shape) == new.map(Self.shape), let texts = patched(block, read, new),
            StandIns.isOpaque(block) || fits(texts)
        {
            return texts
        }
        lost = before
        if let parts = restructured(block, read, new), fits([parts]) { return [parts] }
        lost = before || self.read([block]).map(\.bare) != [block.bare]
        return new.map(names.restored)
    }

    /// The tree without its texts.
    private static func shape(_ n: ADFNode) -> ADFNode {
        var shape = ADFNode(type: n.type, attrs: n.attrs)
        shape.attrs?["localId"] = nil
        if !n.isTextBlock { shape.content = n.content?.map(Self.shape) }
        return shape
    }

    /// The block with its parts added, taken out or moved as in `new`.
    private mutating func restructured(_ block: ADFNode, _ read: [ADFNode], _ new: [ADFNode]) -> ADFNode? {
        guard !StandIns.isOpaque(block) else { return nil }
        var node = block
        let parts = block.content ?? []
        if read.count == 1, new.count == 1, read[0].type == block.type || new[0].type == block.type {
            let (old, new) = (read[0], new[0])
            if new.type == old.type {
                for k in Set((old.attrs ?? [:]).keys).union((new.attrs ?? [:]).keys)
                where k != "localId" && old.attrs?[k] != new.attrs?[k] {
                    node.attrs = node.attrs ?? [:]
                    node.attrs?[k] = new.attrs?[k]
                }
            } else {
                (node.type, node.attrs) = (new.type, new.attrs)
            }
            if block.isTextBlock {
                guard new.isTextBlock else { return nil }
                guard let content = patch([parts], [old.content ?? []], [new.content ?? []])?.first else { return nil }
                if content != parts { node.content = content }
                return node
            }
            let pieces = old.content ?? []
            var reads = pieces.map { [$0] }
            if !["bulletList", "orderedList", "taskList", "table", "tableRow"].contains(block.type) {
                let each = parts.map { self.read([$0]) }
                if each.joined().map(\.bare) == pieces.map(\.bare) { reads = each }
            }
            guard reads.count == parts.count else { return nil }
            node.content = merge(parts, as: reads, new.content ?? [])
            return node
        }
        // A panel, an expand, a column: the editor shows what is in it.
        let each = parts.map { self.read([$0]) }
        guard !block.isTextBlock, each.joined().map(\.bare) == read.map(\.bare) else { return nil }
        node.content = merge(parts, as: each, new)
        return node
    }

    // MARK: Text

    private func leaves(_ n: ADFNode) -> [[ADFNode]] {
        if StandIns.isOpaque(n) { return [[n]] }
        return n.isTextBlock ? [n.content ?? []] : (n.content ?? []).flatMap(leaves)
    }

    /// The block with other words in the same places.
    private mutating func patched(_ block: ADFNode, _ read: [ADFNode], _ new: [ADFNode]) -> [ADFNode]? {
        var old = leaves(block)
        let (from, to) = (read.flatMap(leaves), new.flatMap(leaves))
        let visible = old.indices.filter { !markdown([ADFNode(type: "paragraph", content: old[$0])]).isEmpty }
        let filled = from.indices.filter { !from[$0].isEmpty || !to[$0].isEmpty }
        if visible.count == filled.count {
            for (i, j) in zip(visible, filled) where from[j] != to[j] {
                guard let leaf = patch([old[i]], [from[j]], [to[j]])?.first else { return nil }
                old[i] = leaf
            }
        } else if let all = patch(old, from, to) {
            old = all
        } else {
            return nil
        }
        var rest = old[...]
        return rebuilt(block, &rest)
    }

    private mutating func rebuilt(_ n: ADFNode, _ leaves: inout ArraySlice<[ADFNode]>) -> [ADFNode] {
        if StandIns.isOpaque(n) {
            // Left whole it is a block; what was typed around it, or is left of it, is a paragraph.
            let leaf = leaves.removeFirst()
            let parts = leaf.split { $0 == n }.map { part in
                var part = Array(part)
                part[0].text?.trimPrefix { $0.isWhitespace }
                return ADFNode(type: "paragraph", content: part)
            }.filter { !$0.plainText.allSatisfy(\.isWhitespace) }
            guard let at = leaf.firstIndex(of: n) else { return parts }
            return at == 0 ? [n] + parts : Array(parts.prefix(1)) + [n] + parts.dropFirst()
        }
        var node = n
        if n.isTextBlock {
            let content = leaves.removeFirst()
            if content != n.content ?? [] { node.content = content }
        } else {
            node.content = n.content.map { parts in parts.flatMap { rebuilt($0, &leaves) } }
        }
        return [node]
    }

    /// Inline nodes as characters, for one leaf after another.
    private struct Run {
        enum Sign: Hashable {
            case character(Character)
            case node(String)
        }
        var nodes: [ADFNode] = []
        var signs: [Sign] = []
        /// By sign: its node, its leaf.
        var node: [Int] = []
        var leaf: [Int] = []

        init(_ leaves: [[ADFNode]], _ names: StandIns) {
            for (l, leaf) in leaves.enumerated() {
                for n in leaf {
                    var own: [Sign]
                    switch n.type {
                    case "hardBreak": own = [.node("\n")]
                    case "mention":
                        own = [.node(n.attr("text").map { $0.hasPrefix("@") ? $0 : "@" + $0 } ?? "@someone")]
                    default: own = (names.text(inline: n) ?? n.plainText).map(Sign.character)
                    }
                    if own.isEmpty { own = [.node(n.type)] }
                    signs += own
                    node += own.map { _ in nodes.count }
                    self.leaf += own.map { _ in l }
                    nodes.append(n)
                }
            }
        }

        func marks(_ i: Int) -> [ADFMark] { nodes[node[i]].marks ?? [] }

        /// For each sign of `other`, the one here that it is: whole words first, then the letters a word kept.
        func matched(in other: Run) -> [Int?] {
            func words(_ run: Run) -> [ArraySlice<Sign>] {
                var out: [ArraySlice<Sign>] = []
                var start = 0
                func isLetter(_ i: Int) -> Bool {
                    if case .character(let c) = run.signs[i] { c.isLetter || c.isNumber } else { false }
                }
                for i in run.signs.indices {
                    let next = i + 1
                    guard next == run.signs.count || run.leaf[i] != run.leaf[next] || !isLetter(i) || !isLetter(next)
                    else { continue }
                    out.append(run.signs[start...i])
                    start = next
                }
                return out
            }
            let (a, b) = (words(self), words(other))
            var out = [Int?](repeating: nil, count: other.signs.count)
            var (fromA, fromB) = (0, 0)
            for (i, j) in matches(a, b).map({ (a[$0], b[$1]) }) + [
                (signs[signs.count...], other.signs[other.signs.count...])
            ] {
                let (gone, came) = (signs[fromA..<i.startIndex], other.signs[fromB..<j.startIndex])
                let start = zip(gone, came).prefix { $0 == $1 }.count
                let end = zip(gone.dropFirst(start).reversed(), came.dropFirst(start).reversed()).prefix { $0 == $1 }
                    .count
                // Two words with a letter in common are still two words.
                if 2 * (start + end) >= min(gone.count, came.count) {
                    for k in 0..<start { out[fromB + k] = fromA + k }
                    for k in 0..<end { out[j.startIndex - 1 - k] = i.startIndex - 1 - k }
                }
                for k in 0..<i.count { out[j.startIndex + k] = i.startIndex + k }
                (fromA, fromB) = (i.endIndex, j.endIndex)
            }
            return out
        }
    }

    /// A sign of the outcome: of an original node, or of a new one.
    private struct Piece {
        var origin: Int?
        var source: Int?
        var marks: [ADFMark]
        var sign: Run.Sign
        var typed = false
    }

    /// Inline content, leaf by leaf, with the edit that made `new` of what it reads as. Nil where that edit is to
    /// something only the Markdown has.
    private mutating func patch(_ content: [[ADFNode]], _ read: [[ADFNode]], _ new: [[ADFNode]]) -> [[ADFNode]]? {
        guard !content.isEmpty else { return nil }
        let (o, r, n) = (Run(content, names), Run(read, names), Run(new, names))
        let origins = o.matched(in: r)
        let kept = r.matched(in: n)
        let isRead = Set(origins.compactMap { $0 })
        var out = [[Piece]](repeating: [], count: content.count)
        var leaf = 0
        var (nextO, nextR, i) = (0, 0, 0)
        func original(_ a: Int) -> Piece {
            Piece(origin: o.node[a], source: nil, marks: o.marks(a), sign: o.signs[a])
        }
        // What the Markdown left out, such as a space at the end of a line, stays.
        func skip(to a: Int) {
            for k in nextO..<max(nextO, a) where !isRead.contains(k) { out[o.leaf[k]].append(original(k)) }
            nextO = max(nextO, a)
        }
        while true {
            let end = kept[i...].firstIndex { $0 != nil } ?? n.signs.count
            let stop = end < n.signs.count ? kept[end]! : r.signs.count
            guard (nextR..<stop).allSatisfy({ origins[$0] != nil }) else { return nil }
            let gone = (nextR..<stop).map { origins[$0]! }
            let replaced = Set(gone.map { o.node[$0] }).count == 1 ? gone.first : nil
            for k in i..<end {
                var piece = Piece(origin: nil, source: n.node[k], marks: n.marks(k), sign: n.signs[k], typed: true)
                let before = nextR > 0 ? origins[nextR - 1] : nil
                let after = stop < r.signs.count ? origins[stop] : nil
                if case .character(let c) = n.signs[k] {
                    if let replaced, o.nodes[o.node[replaced]].type != "mention" {
                        piece.origin = o.node[replaced]
                        piece.marks = remarked(o.marks(replaced), r.marks(nextR), n.marks(k))
                    } else if let before, let after, o.node[before] == o.node[after] {
                        piece.origin = o.node[before]
                        piece.marks = remarked(o.marks(before), r.marks(nextR - 1), n.marks(k))
                    } else {
                        // Typed where two nodes meet: a letter goes with the word it is in.
                        let sides = [(before, nextR - 1), (after, stop)]
                        let isSpace = { (s: Run.Sign) in
                            if case .character(let c) = s { c.isWhitespace } else { true }
                        }
                        let turn = !c.isWhitespace && after != nil && (before.map { isSpace(o.signs[$0]) } ?? true)
                        for case (let a?, let at) in turn ? sides.reversed() : sides
                        where o.nodes[o.node[a]].type == "text" && r.marks(at) == n.marks(k) {
                            piece.origin = o.node[a]
                            piece.marks = o.marks(a)
                            break
                        }
                    }
                }
                if let at = piece.origin ?? (before ?? after).map({ o.node[$0] }), let a = o.node.firstIndex(of: at) {
                    leaf = o.leaf[a]
                }
                out[leaf].append(piece)
            }
            guard end < n.signs.count else { break }
            if let a = origins[stop] {
                skip(to: a)
                var piece = original(a)
                piece.source = n.node[end]
                piece.marks = remarked(piece.marks, r.marks(stop), n.marks(end))
                leaf = o.leaf[a]
                out[leaf].append(piece)
                nextO = a + 1
            }
            (i, nextR) = (end + 1, stop + 1)
        }
        skip(to: o.signs.count)
        return out.map { joined($0, o, n) }
    }

    /// The original's marks with the change the edit made to those Markdown has.
    private func remarked(_ marks: [ADFMark], _ old: [ADFMark], _ new: [ADFMark]) -> [ADFMark] {
        guard old != new else { return marks }
        var out = marks.compactMap { mark -> ADFMark? in
            guard let was = old.first(where: { $0.type == mark.type }) else { return mark }
            guard let now = new.first(where: { $0.type == mark.type }) else { return nil }
            return was == now
                ? mark : ADFMark(type: mark.type, attrs: (mark.attrs ?? [:]).merging(now.attrs ?? [:]) { $1 })
        }
        // One that was there before and not in the original is the reader's, as an address in plain text gets.
        out += new.filter { mark in !(out + old).contains { $0.type == mark.type } }
        // Jira refuses code with any mark but a link.
        return out.contains { $0.type == "code" } ? out.filter { ["code", "link"].contains($0.type) } : out
    }

    private mutating func joined(_ pieces: [Piece], _ o: Run, _ n: Run) -> [ADFNode] {
        var out: [ADFNode] = []
        var rest = pieces[...]
        while let first = rest.first {
            let original = first.origin.map { o.nodes[$0] }
            let isText = original.map { $0.type == "text" } ?? true
            let group = rest.prefix {
                $0.origin == first.origin && (!isText || $0.marks == first.marks)
                    && (first.origin != nil || $0.source == first.source)
            }
            rest = rest.dropFirst(group.count)
            let text = String(
                group.compactMap { if case .character(let c) = $0.sign { c } else { nil } })
            if isText {
                guard var node = original ?? first.source.map({ n.nodes[$0] }) else { continue }
                if node.type == "text" {
                    let marks = first.marks.compactMap { $0.source(of: node.text ?? "", now: text) }
                    node.text = text
                    if (node.marks ?? []) != marks { node.marks = marks.isEmpty ? nil : marks }
                }
                out.append(node)
                continue
            }
            guard var node = original else { continue }
            let link = first.source.map { n.nodes[$0] }.flatMap { $0.marks?.first { $0.type == "link" } }?.attrs?[
                "href"]
            let whole = group.count == o.node.filter { $0 == first.origin }.count && !group.contains(where: \.typed)
            if whole, node.attr("url") == nil || link == nil || link == node.attrs?["url"] {
                out.append(node)
            } else if node.type == "status", !text.isEmpty {
                node.attrs?["text"] = .string(text)
                out.append(node)
            } else if node.attr("url") != nil, link == .string(text) {
                node.attrs?["url"] = .string(text)
                out.append(node)
            } else {
                // Not the thing itself any more.
                lost = lost || !["emoji", "inlineCard"].contains(node.type)
                out += Dictionary(grouping: group.filter { $0.source != nil }) { $0.source! }.sorted { $0.key < $1.key }
                    .map { source, pieces in
                        var node = n.nodes[source]
                        node.text = String(pieces.compactMap { if case .character(let c) = $0.sign { c } else { nil } })
                        return node
                    }
            }
        }
        return out
    }
}

extension ADFMark {
    /// A mark with the markup its text stands for, `text` changed to `new` in that too. Nil where that is not in it: the
    /// text goes out as it is then. Any other mark stays.
    fileprivate func source(of text: String, now new: String) -> ADFMark? {
        guard type == "wiki", text != new, let source = attrs?["wiki"]?.string else { return self }
        guard let place = source.range(of: text) else { return nil }
        return ADFMark(type: type, attrs: ["wiki": .string(source.replacingCharacters(in: place, with: new))])
    }
}

// MARK: - Two edits

/// Two edits of one document: a block only one of them changed is that one's.
private struct ThreeWay {
    /// Where both changed a block: mine, or neither.
    let mineWins: Bool

    /// Nil where both changed the same block.
    func merge(_ base: [ADFNode], _ mine: [ADFNode], _ theirs: [ADFNode]) -> [ADFNode]? {
        let (b, m, t) = (base.map(\.bare), mine.map(\.bare), theirs.map(\.bare))
        let inMine = Dictionary(uniqueKeysWithValues: matches(b, m))
        let inTheirs = Dictionary(uniqueKeysWithValues: matches(b, t))
        var out: [ADFNode] = []
        var from = (0, 0, 0)
        for i in Array(b.indices) + [b.count] {
            guard let j = i == b.count ? m.count : inMine[i], let k = i == b.count ? t.count : inTheirs[i] else {
                continue
            }
            let (x, y, z) = (from.0..<i, from.1..<j, from.2..<k)
            if b[x] == m[y] {
                out += theirs[z]
            } else if b[x] == t[z] || m[y] == t[z] {
                out += mine[y]
            } else if x.isEmpty {
                out += theirs[z] + mine[y]
            } else if x.count == y.count, x.count == z.count {
                for (n, (i, j)) in zip(x, zip(y, z)) {
                    guard let one = merge(base[n], mine[i], theirs[j]) else { return nil }
                    out.append(one)
                }
            } else if mineWins {
                out += mine[y]
            } else {
                return nil
            }
            if i < b.count { out.append(theirs[k]) }
            from = (i + 1, j + 1, k + 1)
        }
        return out
    }

    private func merge(_ base: ADFNode, _ mine: ADFNode, _ theirs: ADFNode) -> ADFNode? {
        if mine.bare == base.bare { return theirs }
        if theirs.bare == base.bare || mine.bare == theirs.bare { return mine }
        if !base.isTextBlock, let b = base.content, let m = mine.content, let t = theirs.content,
            base.type == mine.type, base.type == theirs.type, base.attrs == mine.attrs || base.attrs == theirs.attrs,
            let content = merge(b, m, t)
        {
            var node = base.attrs == mine.attrs ? theirs : mine
            node.content = content
            return node
        }
        return mineWins ? mine : nil
    }
}

// MARK: - Server's markup

/// Writes blocks into the markup they came from: a block that is still there keeps its very text.
struct WikiRewriter {
    let names: [String: String]
    /// Markup beside the edit was written anew with it.
    private(set) var lost = false

    fileprivate func read(_ lines: some Sequence<String>, _ newline: String = "\n") -> [ADFNode] {
        ADFNode.document(wiki: lines.joined(separator: newline)).namingMentions(names).content ?? []
    }

    mutating func rewrite(_ wiki: String, as blocks: [ADFNode]) -> String {
        // Jira's own editor ends each line in "\r\n": new ones get that too.
        let plain = wiki.replacingOccurrences(of: "\r\n", with: "\n")
        if plain != wiki, plain.replacingOccurrences(of: "\n", with: "\r\n") == wiki {
            return rewrite(plain, as: blocks).replacingOccurrences(of: "\n", with: "\r\n")
        }
        let lines = Self.lines(wiki)
        return rewrite(lines, "\n", chunks(lines), as: blocks, reading: blocks.map(\.bare))
    }

    /// The lines each block stands in, with what they read as: together as much as all the lines do. Lines that read
    /// otherwise on their own stay with those after them, or before.
    func chunks(_ lines: [String]) -> [(lines: Range<Int>, blocks: [ADFNode])] {
        chunks(lines, Self.blocks(lines), "\n")
    }

    private func chunks(
        _ lines: [String], _ runs: [Range<Int>], _ newline: String
    ) -> [(lines: Range<Int>, blocks: [ADFNode])] {
        let all = read(lines, newline).map(\.bare)
        var out: [(lines: Range<Int>, blocks: [ADFNode])] = []
        var done = 0
        var open: Int?
        for next in runs {
            func reads(_ from: Int, as start: Int) -> (lines: Range<Int>, blocks: [ADFNode])? {
                let blocks = read(lines[from..<next.upperBound], newline)
                let fits = start + blocks.count <= all.count && zip(blocks, all[start...]).allSatisfy { $0.bare == $1 }
                return fits ? (from..<next.upperBound, blocks) : nil
            }
            let first = open ?? next.lowerBound
            if let chunk = reads(first, as: done) {
                // Markup that shows nothing, as a break alone, stays where it is, like an empty line.
                if !chunk.blocks.isEmpty { out.append(chunk) }
                (done, open) = (done + chunk.blocks.count, nil)
            } else if let last = out.last,
                let chunk = reads(last.lines.lowerBound, as: done - last.blocks.count)
            {
                out[out.count - 1] = chunk
                (done, open) = (done - last.blocks.count + chunk.blocks.count, nil)
            } else {
                open = first
            }
        }
        // The last lines have no more after them to stay with, so those before do.
        while done < all.count || open != nil, let last = lines.lastIndex(where: { !Self.isBlank($0) }) {
            let before = out.popLast()
            let range = (before?.lines.lowerBound ?? lines.firstIndex { !Self.isBlank($0) }!)..<last + 1
            let blocks = read(lines[range], newline)
            done -= before?.blocks.count ?? done
            guard out.isEmpty || blocks.map(\.bare) == Array(all[done...]) else { continue }
            out.append((range, blocks))
            break
        }
        return out
    }

    /// A text cut where a block can start or end in the middle of a line: at a macro, or its tag, and at a picture.
    private static func parts(_ text: String) -> [String] {
        // Monospace and colours stand in a paragraph's text.
        let tags =
            /\{\{|\{color[^{}\n]*\}|\{(code|noformat|quote|panel)(?::[^}\n]*)?\}(?s:.*?)\{\1\}|\{[^{}\n]+\}|![^\s!][^!\n]*!/
        var parts: [String] = []
        var start = text.startIndex
        for tag in text.matches(of: tags.matchingSemantics(.unicodeScalar))
        where !tag.0.hasPrefix("{{") && !tag.0.hasPrefix("{color") {
            let end = text[tag.range.upperBound...].firstIndex { !$0.isWhitespace } ?? text.endIndex
            parts += [String(text[start..<tag.range.lowerBound]), String(text[tag.range.lowerBound..<end])]
            start = end
        }
        return parts + [String(text[start...])]
    }

    /// Cut at each newline alone, where "\r\n" is one character of a string.
    static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }

    private static func isBlank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }

    /// Runs of lines of one kind, as Jira parts them.
    private static func blocks(_ lines: [String]) -> [Range<Int>] {
        func kind(_ line: String) -> String {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return "" }
            if let m = t.prefixMatch(of: /\{(code|noformat|quote|panel)(?::[^}]*)?\}/) { return "{\(m.1)}" }
            if t.prefixMatch(of: /h[1-6]\.|bq\.|-{4,}$/) != nil { return "line" }
            if t.hasPrefix("|") { return "table" }
            return t.prefixMatch(of: /(?:[*#]+|-)\s/) != nil ? "list" : "text"
        }
        var out: [Range<Int>] = []
        var i = 0
        while i < lines.count {
            let start = i
            var run = kind(lines[i])
            if run.hasPrefix("{") {
                // To the closing tag. Text right after that starts a paragraph.
                let t = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
                var rest = String(t[t.firstIndex(of: "}")!...].dropFirst())
                while !rest.contains(run), i + 1 < lines.count {
                    i += 1
                    rest = lines[i]
                }
                run = rest.range(of: run).map { isBlank(String(rest[$0.upperBound...])) } == false ? "text" : "line"
            }
            i += 1
            while ["table", "list", "text"].contains(run), i < lines.count, kind(lines[i]) == run { i += 1 }
            if !run.isEmpty { out.append(start..<i) }
        }
        return out
    }

    /// The lines, or the parts of one, with each block that is still there in its very text. What stands after one goes
    /// with it. An empty line comes between two that were no neighbours, and before or after a changed one where that
    /// would not read as `wanted` without.
    private mutating func rewrite(
        _ lines: [String], _ newline: String, _ chunks: [(lines: Range<Int>, blocks: [ADFNode])], as new: [ADFNode],
        reading wanted: [ADFNode]
    ) -> String {
        guard let head = chunks.first?.lines.lowerBound, let tail = chunks.last?.lines.upperBound else {
            return ((lines.allSatisfy(Self.isBlank) ? [] : lines + [""]) + written(new)).joined(separator: "\n")
        }
        var pieces: [(index: Int?, text: String, after: String, isChanged: Bool)] = []
        for slot in slots(chunks.map(\.blocks), new) {
            switch slot {
            case .new(let j): pieces.append((nil, written([new[j]]).joined(separator: "\n"), "", false))
            case .same(let i), .changed(let i, _):
                var text = lines[chunks[i].lines].joined(separator: newline)
                let blank = text.unicodeScalars.reversed().prefix { $0.properties.isWhitespace }.count
                var after = String(text.unicodeScalars.suffix(blank))
                text.unicodeScalars.removeLast(blank)
                if i + 1 < chunks.count {
                    let between = lines[chunks[i].lines.upperBound..<chunks[i + 1].lines.lowerBound]
                    after += newline + between.map { $0 + newline }.joined()
                }
                guard case .changed(_, let range) = slot else {
                    pieces.append((i, text, after, false))
                    continue
                }
                text = rewrite(Self.lines(text), chunks[i].blocks, as: Array(new[range])).joined(separator: "\n")
                pieces.append((i, text, after, true))
            }
        }
        var touches = false
        func text(apart: (before: Bool, after: Bool)) -> String {
            var out = ""
            for (last, next) in zip([nil] + pieces, pieces) {
                if let last, !out.isEmpty {
                    out += last.after
                    let isNeighbour = next.index != nil && last.index.map { $0 + 1 } == next.index
                    let blank = out.unicodeScalars.reversed().prefix { $0.properties.isWhitespace }.count { $0 == "\n" }
                    if blank < 2 {
                        touches = touches || last.isChanged || next.isChanged
                        if !isNeighbour || apart.before && next.isChanged || apart.after && last.isChanged {
                            out += String(repeating: "\n", count: 2 - blank)
                        }
                    }
                }
                out += next.text
            }
            if let last = pieces.last, last.index == chunks.count - 1 { out += last.after }
            return (lines[..<head] + (out.isEmpty ? [] : [out]) + lines[tail...]).joined(separator: newline)
        }
        let first = text(apart: (false, false))
        guard touches, read([first]).map(\.bare) != wanted else { return first }
        return [(true, false), (false, true), (true, true)].lazy.map { text(apart: $0) }
            .first { read([$0]).map(\.bare) == wanted } ?? first
    }

    private static func isList(_ n: ADFNode) -> Bool { ["bulletList", "orderedList"].contains(n.type) }

    /// A table's rows or a list's items at every depth, each a block of its own. An item has its marker for a text.
    private static func units(_ n: ADFNode, under marker: String = "") -> [ADFNode] {
        guard isList(n) else {
            return n.type == "table"
                ? (n.content ?? []).map { ADFNode(type: n.type, attrs: n.attrs, content: [$0]) } : []
        }
        let marker = marker + (n.type == "orderedList" ? "#" : n.attr("wiki") ?? "*")
        return (n.content ?? []).flatMap { item in
            let lead = (item.content ?? []).prefix { !isList($0) }
            var own = item
            own.content = Array(lead)
            let unit = ADFNode(type: n.type, text: marker, attrs: n.attrs, content: [own])
            return (lead.isEmpty ? [] : [unit])
                + (item.content ?? []).dropFirst(lead.count).flatMap { units($0, under: marker) }
        }
    }

    /// The lines of a list or a table with each item or row that is still there in its very text.
    private func rewrite(_ lines: [String], _ old: ADFNode, as new: ADFNode) -> [String]? {
        let (was, now) = (Self.units(old), Self.units(new))
        let marker = old.type == "table" ? /\s*\|/ : /\s*[*#\-]+\s/
        let starts = lines.indices.filter { lines[$0].prefixMatch(of: marker) != nil }
        guard !was.isEmpty, !now.isEmpty, starts.count == was.count, starts[0] == 0 else { return nil }
        var kept = Dictionary(grouping: was.indices) { was[$0].bare }
        return now.flatMap { unit in
            if let i = kept[unit.bare]?.first {
                kept[unit.bare]!.removeFirst()
                return Array(lines[starts[i]..<(i + 1 < starts.count ? starts[i + 1] : lines.count)])
            }
            var own = written([unit])
            if let marker = unit.text { own[0] = marker + own[0].dropFirst() }
            return own
        }
    }

    /// Lists with what their items hold besides text and lists put after them, as the lines stand.
    private static func unnested(_ blocks: [ADFNode]) -> [ADFNode] {
        return blocks.flatMap { list -> [ADFNode] in
            guard isList(list), let items = list.content else { return [list] }
            var (out, run): ([ADFNode], [ADFNode]) = ([], [])
            for var item in items {
                let parts = unnested(item.content ?? [])
                let end = parts.indices.dropFirst().first { !isList(parts[$0]) } ?? parts.count
                item.content = Array(parts[..<end])
                run.append(item)
                guard end < parts.count else { continue }
                out += [ADFNode(type: list.type, attrs: list.attrs, content: run)] + parts[end...]
                run = []
            }
            return run.isEmpty ? out : out + [ADFNode(type: list.type, attrs: list.attrs, content: run)]
        }
    }

    private func written(_ blocks: [ADFNode]) -> [String] {
        Self.lines(ADFNode(type: "doc", content: blocks).wiki)
    }

    /// One block's lines, rewritten as few as will do.
    private mutating func rewrite(_ lines: [String], _ old: [ADFNode], as new: [ADFNode]) -> [String] {
        let (whole, wanted, before) = (lines.joined(separator: "\n"), new.map(\.bare), lost)
        func fits(_ text: [String]) -> Bool { read(text).map(\.bare) == wanted }
        // A panel's or a quote's tags stay, and its blocks are blocks again.
        let box = /(?s)(\s*\{(quote|panel)(?::[^}]*)?\}(?:[ \t\r]*\n)?)(.*?)(\n?[ \t]*\{\2\}\s*)/
        if old.count == 1, new.count == 1, old[0].type == new[0].type,
            let m = whole.wholeMatch(of: box.matchingSemantics(.unicodeScalar))
        {
            let body = Self.lines(String(m.3))
            let title = (old[0].content ?? []).count - read(body).count  // which the page shows as the first line
            let inner = new[0].content ?? []
            if title == 0 || title == 1 && inner.first == old[0].content?.first {
                let inner = Array(inner.dropFirst(title))
                let text = rewrite(body, "\n", chunks(body), as: inner, reading: inner.map(\.bare))
                let all = Self.lines(m.1 + text + m.4)
                if fits(all) { return all }
                lost = before
            }
        }
        // With no empty line after it, a list's item has all that follows in it.
        let runs = Self.blocks(lines).map { (lines: $0, blocks: read(lines[$0])) }.filter { !$0.blocks.isEmpty }
        if runs.count > 1, runs.flatMap(\.blocks).map(\.bare) == Self.unnested(old).map(\.bare) {
            let text = Self.lines(rewrite(lines, "\n", runs, as: Self.unnested(new), reading: wanted))
            if fits(text) { return text }
            lost = before
        }
        var least: [String]?
        let parts = old.count > 1 ? Self.parts(whole) : []
        let pieces = chunks(parts, parts.indices.map { $0..<$0 + 1 }, "")
        if pieces.count > 1 {
            least = Self.lines(rewrite(parts, "", pieces, as: new, reading: wanted))
            if fits(least!) { return least! }
            lost = before
        }
        let (from, to) = (written(old), written(new))
        var out = to
        if from.count == lines.count {
            // Line for line: an unchanged one keeps its text, whatever way it was typed.
            out = []
            var (a, b) = (0, 0)
            for (i, j) in matches(from, to) + [(from.count, to.count)] {
                let each = i - a == j - b
                out += (b..<j).map { n in
                    guard each else { return to[n] }
                    let line = lines[a + n - b]
                    return retyped(line, from[a + n - b], to[n]) { read([$0]).map(\.bare) == read([to[n]]).map(\.bare) }
                        ?? to[n]
                }
                if i < lines.count { out.append(lines[i]) }
                (a, b) = (i + 1, j + 1)
            }
            if fits(out) { return out }
        }
        let text = retyped(whole, from.joined(separator: "\n"), to.joined(separator: "\n")) {
            fits(Self.lines($0))
        }
        if let text { return Self.lines(text) }
        if old.count == 1, new.count == 1, let text = rewrite(lines, old[0], as: new[0]) {
            if fits(text) { return text }
            least = text
        }
        // Written anew, and with the edit what is beside it: lines that stood there in other words, or that show nothing.
        func shown(_ lines: [String]) -> [String] {
            lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let kept = matches(shown(from), shown(to)).map { shown(from)[$0.0] }
        lost =
            lost || matches(kept, shown(lines)).count < kept.count
            || lines.contains { !Self.isBlank($0) && read([$0]).isEmpty }
        // Where not even the writer's own lines read as wanted, those with the fewest changes do.
        return fits(to) ? to : least ?? out
    }

    /// `text`, which the writer puts as `old`, with the change that makes `new` of that: the same letters typed at the
    /// place that reads as `fits` wants.
    private func retyped(_ text: String, _ old: String, _ new: String, _ fits: (String) -> Bool) -> String? {
        let (a, b) = (Array(old), Array(new))
        let start = zip(a, b).prefix { $0 == $1 }.count
        let end = zip(a[start...].reversed(), b[start...].reversed()).prefix { $0 == $1 }.count
        for context in [24, 8, 3, 1, 0] {
            let (from, to) = (max(0, start - context), min(a.count, a.count - end + context))
            let (was, now) = (
                String(a[from..<to]), String(a[from..<start] + b[start..<b.count - end] + a[(a.count - end)..<to])
            )
            guard !was.isEmpty else { return nil }
            var places: [Range<String.Index>] = []
            var at = text.startIndex
            while let found = text.range(of: was, options: .literal, range: at..<text.endIndex) {
                places.append(found)
                at = text.index(after: found.lowerBound)
            }
            let about = text.index(text.startIndex, offsetBy: from, limitedBy: text.endIndex) ?? text.endIndex
            let near = places.sorted {
                abs(text.utf16.distance(from: about, to: $0.lowerBound))
                    < abs(text.utf16.distance(from: about, to: $1.lowerBound))
            }
            // ponytail: twenty places at most; a word that stands more often in one block has the block written anew
            for place in near.prefix(20) {
                let out = text.replacingCharacters(in: place, with: now)
                if fits(out) { return out }
            }
        }
        return nil
    }
}
