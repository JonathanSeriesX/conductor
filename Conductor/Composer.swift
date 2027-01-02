import SwiftUI

/// Markdown text editor with a formatting bar, @mention autocomplete and a preview of what Jira will
/// show. `mentions` collects display name → accountId so the converter can turn "@Name" into real
/// mention nodes. With `uploadImage`, pasting an image uploads it and inserts a link to it.
struct Composer: View {
    /// Behind what is being typed: whatever acts on it calls `handOverTyping` first.
    @Binding var text: String
    @Binding var mentions: [String: String]
    /// A comment or reply, whose other boxes show what is typed here at once; nil for a text of this editor alone.
    var draft: LiveDraft?
    var placeholder: LocalizedStringKey = "Write something…"
    var minHeight: CGFloat = 60
    var maxHeight: CGFloat = 260
    /// Uploads pasted image data as an attachment and returns its URL.
    var uploadImage: ((Data, String) async throws -> URL)?
    /// Lets the owner move focus into the editor, e.g. from the Add Comment menu item.
    var focus: FocusState<Bool>.Binding?
    /// Add Comment also works while Preview has replaced the text view.
    var focusRequest = 0
    /// The owner's Save or Comment buttons, on the format bar's right, so nothing moves when editing starts.
    var actions: AnyView = AnyView(EmptyView())
    /// Keeps the text as the draft on disk, on every key: `text` does not have it yet.
    var keep: (String) -> Void = { _ in }
    /// False in an AppKit row, which passes no click outside its frame: there the suggestions take room under the box.
    var floatingSuggestions = true
    /// Once the box has state of its own, a preview must leave it with its issue.
    var onUse: (() -> Void)?
    @FocusState private var ownFocus: Bool
    @Environment(\.jira) private var jira
    @State private var candidates: [JiraUser] = []
    @State private var preview = false
    @State private var uploads = 0
    @State private var error: String?
    /// Row of the suggestion list the arrow keys point at.
    @State private var highlighted = 0
    /// What is typed and not in `text` yet: see `listen`.
    @State private var typed = Typed()
    /// Goes up when SwiftUI has to look at the text view again: its box needs another height, or its text went to the
    /// owner, who may have set the one SwiftUI last saw since.
    @State private var looks = 0
    private var isFocused: Bool { focus?.wrappedValue ?? ownFocus }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if preview {
                DescriptionText(
                    node: .document(markdown: current, mentions: mentions), attachments: [], loadImage: { _, _ in nil },
                    onPreview: { _ in }, client: jira?.client, toggleTask: nil
                )
                .padding(.horizontal, -TextLayout.pad)  // the view's gutter for code pills, outside the box's text
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
                .padding(10)
                .background(.quaternary.opacity(0.2), in: .rect(cornerRadius: 10))
                // Typed in another window's box.
                .onReceive(
                    Drafts.shared.changes.throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
                ) {
                    draft?.handOver()
                }
            } else {
                editor
                    // The suggestions float above the box, as Slack's do, and take no room: nothing below moves.
                    // Above rather than below, since whatever is above was drawn first and cannot cover them.
                    // Hung from a zero-height line on the box's top edge; an alignment guide on the list itself
                    // was ignored inside the conditional.
                    .overlay(alignment: .top) {
                        Color.clear.frame(height: 0).overlay(alignment: .bottomLeading) {
                            if floatingSuggestions, !candidates.isEmpty { suggestions.padding(.bottom, 4) }
                        }
                    }
                if !floatingSuggestions, !candidates.isEmpty { suggestions }
            }
            formatBar
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .onChange(of: isFocused || preview || draft == nil && !text.isEmpty) { _, used in
            if used { onUse?() }
        }
        .onChange(of: isFocused) { _, on in
            if on { tune() } else { handOver(typed) }
        }
        .onChange(of: focusRequest) {
            guard focusRequest > 0 else { return }
            preview = false
            focusEditor()
        }
        .onChange(of: text) {
            if text.isEmpty { preview = false }
            if let ahead = typed.ahead, ahead.over != text {  // the owner's own: what was typed goes
                typed.ahead = nil
            }
            // Not in the draft's other boxes.
            let typing = draft == nil || textView != nil && textView === NSApp.keyWindow?.firstResponder
            suggest(before: typing ? current[..<range.lowerBound] : "")
        }
        .onDisappear {
            Self.handOverTyping()
            typed.search?.cancel()
            typed.uploadSession += 1
        }
    }

    // MARK: Typing

    /// A class, so that a keystroke changes no SwiftUI state.
    @MainActor private final class Typed {
        /// The text view's text while it is ahead of the owner's, and the owner's it was typed over: once the owner's is
        /// another, the owner's counts. Held, as a text view on its way out of the page may have the owner's again.
        var ahead: (text: String, over: String)?
        /// The text as it reads on screen, for the `Editor` that is kept: while SwiftUI updates, the `Composer` that made it
        /// still has the owner's text of that time.
        var latest = ""
        /// The name being typed after an "@", and the search for it.
        var query = ""
        var search: Task<Void, Never>?
        var uploadSession = 0
        weak var box: Box?
        /// Where the text ended in the text view at the last key, down to the box's `maxHeight`.
        var bottom: CGFloat = 0
    }

    /// Of the box's grey around the text view.
    private static let rim: CGFloat = 6

    /// An empty view as large as the box, to tell the text view SwiftUI made in it from the page's others. It hears of
    /// that one's edits (see `listen`), and of another width, at which the lines break elsewhere.
    private final class Box: NSView {
        var edited: (NSTextView, Bool) -> Void = { _, _ in }
        /// The draft's text changed, here or in another of its boxes.
        var mirrored: (NSTextView) -> Void = { _ in }
        var rewrapped: () -> Void = {}
        var draft: LiveDraft? { didSet { if draft !== oldValue { join() } } }
        /// The text view shows `draft` itself: nothing SwiftUI has for it counts.
        var isJoined: Bool { draft != nil && observedEditor?.textContentStorage === draft?.content }
        private weak var observedEditor: NSTextView?
        /// The text view's own text, where SwiftUI has no say in it: the draft's, or one with a word that an input method
        /// is still composing, of which no edit has told yet.
        var own: String? { observedEditor.flatMap { isJoined || $0.hasMarkedText() ? Composer.text(of: $0) : nil } }
        override func setFrameSize(_ size: NSSize) {
            let was = frame.width
            super.setFrameSize(size)
            if size.width != was { rewrapped() }
        }

        /// The grey rim around the text takes a press as the text view's own inset would (CON-524).
        override func hitTest(_ point: NSPoint) -> NSView? {
            let p = convert(point, from: superview)
            return bounds.contains(p) && !bounds.insetBy(dx: Composer.rim, dy: Composer.rim).contains(p) ? self : nil
        }

        /// The text's pointer there. As a `pointerStyle` of SwiftUI's it stayed on beside a box in the thread.
        override func resetCursorRects() {
            for edge in [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge] {
                addCursorRect(bounds.divided(atDistance: Composer.rim, from: edge).slice, cursor: .iBeam)
            }
        }

        /// The press goes to the text beside it. Let go over or under its bounds, the text view would select from there
        /// to the text's start or end: such a press waits for its release, or for a drag into the text.
        override func mouseDown(with event: NSEvent) {
            guard let window, let tv = window.contentView.flatMap(text), let scroll = tv.enclosingScrollView else {
                return super.mouseDown(with: event)
            }
            let shown = scroll.documentVisibleRect
            /// The event level with the text, if it was not.
            func moved(_ e: NSEvent) -> NSEvent? {
                let p = tv.convert(e.locationInWindow, from: nil)
                let y = min(max(p.y, shown.minY), shown.maxY - 1)
                guard y != p.y else { return nil }
                return NSEvent.mouseEvent(
                    with: e.type, location: tv.convert(NSPoint(x: p.x, y: y), to: nil), modifierFlags: e.modifierFlags,
                    timestamp: e.timestamp, windowNumber: e.windowNumber, context: nil, eventNumber: e.eventNumber,
                    clickCount: e.clickCount, pressure: e.pressure)
            }
            window.makeFirstResponder(tv)
            guard let down = moved(event) else { return tv.mouseDown(with: event) }
            while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if next.type == .leftMouseDragged, moved(next) != nil { continue }
                NSApp.postEvent(moved(next) ?? next, atStart: true)
                return tv.mouseDown(with: down)
            }
        }

        private func text(in v: NSView) -> NSTextView? {
            if let tv = v as? NSTextView { return contains(tv) ? tv : nil }
            for v in v.subviews { if let tv = text(in: v) { return tv } }
            return nil
        }

        /// With the page in place, and the text view SwiftUI made in the box.
        override func layout() {
            super.layout()
            join()
        }

        /// Puts the text view on the draft's text and undo, beside those in its other boxes.
        private func join() {
            guard let draft, !isJoined, let tv = observedEditor ?? window?.contentView.flatMap(text) else { return }
            draft.show(in: tv)
            guard tv.textContentStorage === draft.content else { return }
            if let own = tv.delegate as? DraftDelegate {
                own.draft = draft
            } else {
                let own = DraftDelegate(draft, tv.delegate)
                tv.delegate = own
                objc_setAssociatedObject(tv, &DraftDelegate.key, own, .OBJC_ASSOCIATION_RETAIN)
            }
            listen(to: tv)
        }

        func contains(_ tv: NSTextView) -> Bool {
            guard !tv.isFieldEditor, let window, tv.window === window, let scrollView = tv.enclosingScrollView else {
                return false
            }
            return bounds.contains(convert(scrollView.bounds, from: scrollView))
        }

        /// AppKit posts this before the first change. Focus and SwiftUI's update may still be pending.
        @objc func began(_ note: Notification) {
            guard let tv = note.object as? NSTextView, contains(tv) else { return }
            join()
            listen(to: tv)
        }

        func listen(to tv: NSTextView) {
            guard let delegate = tv.delegate else { return }
            let (center, name) = (NotificationCenter.default, NSText.didChangeNotification)
            center.removeObserver(delegate, name: name, object: tv)
            center.removeObserver(self, name: name, object: nil)
            center.addObserver(self, selector: #selector(changed), name: name, object: tv)
            let storageChanged = NSTextStorage.didProcessEditingNotification
            center.removeObserver(self, name: storageChanged, object: nil)
            if let storage = tv.textStorage {
                center.addObserver(self, selector: #selector(restored), name: storageChanged, object: storage)
            }
            observedEditor = tv
        }

        @objc func changed(_ note: Notification) {
            if let tv = note.object as? NSTextView { edited(tv, false) }
        }

        /// AppKit can restore text through its backing storage without posting NSText.didChange.
        @objc func restored(_ note: Notification) {
            guard let tv = observedEditor, let storage = note.object as? NSTextStorage,
                storage.editedMask.contains(.editedCharacters)
            else { return }
            if let undo = draft?.undo ?? tv.undoManager, undo.isUndoing || undo.isRedoing { edited(tv, true) }
            if isJoined { mirrored(tv) }
        }
    }

    /// SwiftUI's own delegate of a text view, but for Undo: that is the draft's, where the window's has the steps of
    /// its other editors too. Lives as long as the text view, and the draft with it.
    private final class DraftDelegate: NSObject, NSTextViewDelegate {
        nonisolated(unsafe) static var key = 0
        var draft: LiveDraft
        /// Held: AppKit goes on telling this delegate of a text view that SwiftUI has let go of.
        nonisolated(unsafe) private let swiftUI: NSTextViewDelegate?
        init(_ draft: LiveDraft, _ swiftUI: NSTextViewDelegate?) { (self.draft, self.swiftUI) = (draft, swiftUI) }
        func undoManager(for view: NSTextView) -> UndoManager? { draft.undo }
        override func responds(to s: Selector!) -> Bool { super.responds(to: s) || swiftUI?.responds(to: s) == true }
        override func forwardingTarget(for s: Selector!) -> Any? { swiftUI }
    }

    private struct BoxView: NSViewRepresentable {
        let typed: Typed
        let draft: LiveDraft?
        let edited: (NSTextView, Bool) -> Void
        let mirrored: (NSTextView) -> Void
        let rewrapped: () -> Void
        func makeNSView(context: Context) -> Box {
            let box = Box()
            typed.box = box
            NotificationCenter.default.addObserver(
                box, selector: #selector(Box.began), name: NSText.didBeginEditingNotification, object: nil)
            return box
        }
        func updateNSView(_ box: Box, context: Context) {
            (box.edited, box.mirrored, box.rewrapped) = (edited, mirrored, rewrapped)
            box.draft = draft
        }
    }

    /// The text as it reads on screen.
    private var current: String {
        if let draft { return draft.latest }
        return if let ahead = typed.ahead, ahead.over == text { ahead.text } else { text }
    }

    /// `NSTextView.string` as a String of its own, read in one go: bridged, every character costs a message.
    private static func text(of tv: NSTextView) -> String {
        guard let s = tv.textStorage?.mutableString, s.length > 0 else { return "" }
        let units = [UInt16](unsafeUninitializedCapacity: s.length) { buffer, count in
            s.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: s.length))
            count = s.length
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// The `handOver` of the composer being typed in.
    private static var waiting: (@MainActor () -> Void)?

    /// Gives its owner what is being typed, whichever composer that is in: before a save, a post or a draft read.
    static func handOverTyping() { waiting?() }

    /// `typed` as it was at the key, not `self.typed`: once its page is gone, a view's state reads as new.
    private func handOver(_ typed: Typed) {
        draft?.handOver()
        guard let ahead = typed.ahead else { return }
        typed.ahead = nil
        Self.waiting = nil
        guard ahead.over == text else { return }
        text = ahead.text
        looks += 1
    }

    /// Takes the text view's edits over from SwiftUI. For each key it compared and copied the whole text, and the
    /// owner's text changed, for which it rebuilt and laid out the page around the editor: 15 ms, and up to 32, in a
    /// long description (CON-315). So a key only changes the text view, and the owner is told when something shows or
    /// asks for it. Should SwiftUI listen again, `editorText` still takes the edit.
    private func listen() {
        if let tv = textView { typed.box?.listen(to: tv) }
    }

    /// After every edit in the text view.
    private func edited(_ tv: NSTextView, onlyIfChanged: Bool) {
        let written = Self.text(of: tv)
        if onlyIfChanged, written.utf8.elementsEqual(current.utf8) { return }
        if let draft, typed.box?.isJoined == true {
            if !draft.isAhead {
                Self.handOverTyping()  // another composer's
                Self.waiting = { [weak draft] in draft?.handOver() }
            }
            draft.typed(written, in: tv)
        }
        // Before anything else: a page made anew for the same issue the next moment takes the owner's text with it.
        keep(written)
        let typed = typed
        typed.latest = written
        if draft != nil {
            // `draft` has it, or `keep` gave it that of a text view which could not join.
        } else if typed.ahead == nil || typed.ahead?.over != text {
            Self.handOverTyping()  // another composer's
            typed.ahead = (written, text)
            Self.waiting = { handOver(typed) }
        } else {
            typed.ahead?.text = written
        }
        // The placeholder and the owner's button follow an empty or a blank text at once.
        guard written.isEmpty == text.isEmpty, hasText(written) == hasText(text) else {
            return handOver(typed)
        }
        // Once the text view is done with the edit, which its layout and its caret wait for.
        DispatchQueue.main.async {
            guard let s = tv.textStorage?.mutableString else { return }
            let caret = min(tv.selectedRange().location, s.length)
            let start = max(caret - 256, 0)
            suggest(before: s.substring(with: NSRange(location: start, length: caret - start))[...])
            if draft == nil, outgrown(tv) { looks += 1 }
        }
    }

    /// After every edit of the draft, in whichever box.
    private func mirrored(_ tv: NSTextView) {
        DispatchQueue.main.async { if outgrown(tv) { looks += 1 } }
    }

    /// The box is sized by the text as of its last look, which can be words behind.
    private func rewrapped() {
        guard typed.ahead != nil || draft?.isAhead == true else { return }
        DispatchQueue.main.async { looks += 1 }  // not in the layout pass that brought the width
    }

    /// Whether what `tv` shows has just grown or shrunk past the box, by the lines the text view has laid out anyway.
    private func outgrown(_ tv: NSTextView) -> Bool {
        guard let layout = tv.textLayoutManager, let box = tv.enclosingScrollView else { return true }
        var bottom = layout.usageBoundsForTextContainer.height
        // An estimate for what is off screen, good enough for a text far past the box: laying out its first lines again
        // on every key at its end cost more than the key.
        if bottom < 2 * maxHeight {
            layout.enumerateTextLayoutFragments(
                from: layout.documentRange.location, options: [.ensuresLayout, .ensuresExtraLineFragment]
            ) {
                bottom = $0.layoutFragmentFrame.maxY
                return bottom < maxHeight
            }
        }
        defer { typed.bottom = bottom }
        // A point: the two lay a line of some scripts out a fraction of one apart. The first step up from `minHeight`, or
        // the last to `maxHeight`, is only a part of a line.
        return bottom != typed.bottom && abs(min(max(bottom + 2, minHeight), maxHeight) - box.frame.height) > 1
    }

    /// An "@name" just before the caret drives the suggestion list; anything else dismisses it. A name just accepted
    /// from the list (followed by its space) is complete and must not open the list again.
    private func suggest(before head: Substring) {
        let query = Self.mentionQuery(before: head, known: mentions.keys) ?? ""
        if query.isEmpty, !candidates.isEmpty { candidates = [] }
        guard query != typed.query else { return }
        typed.query = query
        typed.search?.cancel()
        guard !query.isEmpty, let c = jira?.client else { return }
        typed.search = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = (try? await c.users(matching: query)) ?? []
            guard !Task.isCancelled else { return }
            highlighted = 0
            withAnimation(Motion.animation(.easeOut(duration: 0.15))) {
                candidates = Array(found.filter { $0.active != false }.prefix(5))
            }
        }
    }

    /// The name typed after an "@" that ends `head` (the text before the caret), unless it is a name already accepted.
    /// Only the last characters are searched: a match is at most 32 characters, so it starts within them, and the
    /// same pattern run over the whole text before the caret scanned a 31 000-character description on every
    /// keystroke (CON-315).
    nonisolated static func mentionQuery(before head: Substring, known: some Sequence<String>) -> String? {
        let head = head.suffix(64)
        guard head.contains("@"), let m = head.firstMatch(of: /@([\p{L}\p{N}][\p{L}\p{N} .'-]{0,30})$/) else {
            return nil
        }
        let name = String(m.1)
        return known.contains(where: { name.hasPrefix($0 + " ") || name == $0 }) ? nil : name
    }

    /// One more line than fits even at a conservative 10 pt per line.
    private nonisolated static func sizingLines(_ maxHeight: CGFloat) -> Int {
        Int(max(maxHeight, 0) / 10) + 1
    }

    /// Enough explicit line breaks to fill the box even before wrapping. Once full, the hidden Text
    /// can be blank. Laying out even the first 43 paragraphs slowed undo in a long description (CON-315).
    nonisolated static func fillsBox(_ text: String, maxHeight: CGFloat) -> Bool {
        let bytes = text.utf8
        var start = bytes.startIndex
        for _ in 0..<sizingLines(maxHeight) {
            guard let end = bytes[start...].firstIndex(of: 0x0A) else { return false }
            start = bytes.index(after: end)
        }
        return true
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(candidates.enumerated()), id: \.element.id) { i, u in
                Button {
                    accept(u)
                } label: {
                    HStack(spacing: 8) {
                        Avatar(user: u, size: 18).accessibilityHidden(true)
                        Text(u.displayName)
                        Spacer()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(i == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(width: 260)
        .glassPane(cornerRadius: 10)
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .transition(.opacity)
    }

    // MARK: Formatting

    private var formatBar: some View {
        // The reply box is indented. At the smallest window width, its buttons need a row of their own.
        let buttons = actions.disabled(uploads > 0)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                tools
                Spacer()
                buttons
            }
            VStack(spacing: 6) {
                tools.frame(maxWidth: .infinity, alignment: .leading)
                buttons.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.callout)
    }

    private var tools: some View {
        HStack(spacing: 2) {
            // Shortcuts only while this editor has focus: an issue page can hold several composers.
            tool("bold", "Bold (⌘B)", key: "b") { format("strong") }
            tool("italic", "Italic (⌘I)", key: "i") { format("em") }
            tool("chevron.left.forwardslash.chevron.right", "Code") { format("code") }
            tool("link", "Link (⌘K)", key: "k") { format("link") }
            tool("list.bullet", "Bulleted list") { prefixLine("- ") }
            tool("text.quote", "Quote") { prefixLine("> ") }
            tool("at", "Mention someone") { wrap("@", "") }
            Toggle(isOn: $preview) { Label("Preview", systemImage: preview ? "eye.fill" : "eye") }
                .toggleStyle(.button).buttonStyle(.plain).labelStyle(.iconOnly)
                .foregroundStyle(preview ? Color.accentColor : .secondary)
                .help("Preview as Jira will show it")
                .padding(.leading, 6)
            if uploads > 0 { ProgressView().controlSize(.mini).padding(.leading, 6) }
        }
    }

    private func tool(
        _ symbol: String, _ help: LocalizedStringKey, key: KeyEquivalent? = nil, _ action: @escaping () -> Void
    ) -> some View {
        // A Label, so VoiceOver reads "Quote" rather than the symbol's own name ("Lyrics").
        Button(action: action) {
            Label(help, systemImage: symbol).labelStyle(.iconOnly).frame(width: 24, height: 20).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
        .keyboardShortcut(isFocused ? key.map { KeyboardShortcut($0) } : nil)
        .disabled(preview)
    }

    /// The editor's text view while it has the focus. The selection is read and set on it directly: a SwiftUI
    /// selection binding re-applied its stale value whenever the page re-rendered mid-typing, reversing the text.
    private var textView: NSTextView? {
        guard let box = typed.box, let tv = box.window?.firstResponder as? NSTextView, box.contains(tv)
        else { return nil }
        return tv
    }

    /// The selected range, or the caret, or the end of the text when the editor never had focus.
    private var range: Range<String.Index> {
        let text = current
        if let tv = textView, let r = Range(tv.selectedRange(), in: text) { return r }
        return text.endIndex..<text.endIndex
    }

    /// Selects `r` once the text view shows `newText`, which SwiftUI hands it a moment after the binding changed.
    private func select(_ r: Range<String.Index>, in newText: String, attempt: Int = 0) {
        focusEditor()
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.05)) {
            guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView, tv.string == newText else {
                if attempt < 10 { select(r, in: newText, attempt: attempt + 1) }
                return
            }
            tv.setSelectedRange(NSRange(r, in: newText))
        }
    }

    /// Puts `new` over `r` and selects what `selected` counts out in it. Typed through the text view, so ⌘Z takes it back
    /// like any other keystroke: put in behind it, the earlier keystrokes' undo took out the wrong characters.
    private func replace(_ r: Range<String.Index>, with new: String, selecting selected: Range<Int>) {
        var whole = current
        let old = NSRange(r, in: whole)
        let start = whole.distance(from: whole.startIndex, to: r.lowerBound)
        whole.replaceSubrange(r, with: new)
        let from = whole.index(whole.startIndex, offsetBy: start + selected.lowerBound)
        let selection = from..<whole.index(from, offsetBy: selected.count)
        guard let tv = textView else {
            handOver(typed)
            text = whole
            return select(selection, in: whole)
        }
        tv.breakUndoCoalescing()
        tv.insertText(new, replacementRange: old)
        tv.setSelectedRange(NSRange(selection, in: whole))
        handOver(typed)
    }

    /// Puts the selected words in `mark`'s signs, or takes them out of these.
    private func format(_ mark: String) {
        guard let edit = ADFNode.formatting(current, range, mark) else { return }
        replace(edit.range, with: edit.new, selecting: edit.selected)
    }

    /// Wraps the selection in `left`/`right`, or inserts both with the caret between them.
    private func wrap(_ left: String, _ right: String) {
        let inner = String(current[range])
        replace(range, with: left + inner + right, selecting: left.count..<(left + inner).count)
    }

    /// Puts `marker` at the start of the line holding the caret.
    private func prefixLine(_ marker: String) {
        let (text, caret) = (current, range.lowerBound)
        let lineStart = text[..<caret].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let at = marker.count + text.distance(from: lineStart, to: caret)
        replace(lineStart..<lineStart, with: marker, selecting: at..<at)
    }

    private func focusEditor() {
        if let focus { focus.wrappedValue = true } else { ownFocus = true }
    }

    /// The text view's own switches, set once it is first responder: no Writing Tools (and no Siri button beside
    /// the caret, which macOS 27 adds with them whatever the SwiftUI environment says), no smart quotes or dashes,
    /// which would corrupt code and tables.
    private func tune(attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard let tv = textView else {
                if attempt < 10 { tune(attempt: attempt + 1) }
                return
            }
            tv.writingToolsBehavior = .none
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            listen()
        }
    }

    static func native(_ value: String) -> String {
        var value = value
        value.makeContiguousUTF8()
        return value
    }

    /// TextEditor can hand back a bridged NSString on every edit. Convert once at
    /// the binding boundary so subsequent SwiftUI comparisons and text layout
    /// don't repeatedly traverse that storage on the main thread (CON-315).
    var editorText: Binding<String> {
        Binding(
            // The box's draft: SwiftUI can still have this from the draft before.
            get: { typed.box?.own ?? typed.box?.draft?.latest ?? typed.latest },
            set: { value in
                guard typed.box?.isJoined != true else { return }  // the draft has it
                let value = Self.native(value)
                typed.ahead = nil
                typed.latest = value
                text = value
                listen()
            })
    }

    /// SwiftUI asks TextKit to lay out the whole document for the editor's size on update.
    /// When the edit came from the text view itself it already shows the exact bytes, even on Undo.
    /// Keep that editor through the handover. The owner's own edits still go through TextEditor.
    private struct Editor: View, @MainActor Equatable {
        let binding: Binding<String>
        let update: AnyObject
        @Environment(\.editorSurroundings) private var surroundings
        static func == (a: Self, b: Self) -> Bool { a.update === b.update }
        var body: some View {
            let _ = surroundings
            TextEditor(text: binding).font(.body).scrollContentBackground(.hidden)
        }
    }

    private func update(for shown: String) -> AnyObject {
        if typed.box?.isJoined == true { return typed }
        guard let tv = textView, !tv.hasMarkedText(),
            Self.text(of: tv).utf8.elementsEqual(shown.utf8)
        else { return NSObject() }
        return typed
    }

    @ViewBuilder private var editor: some View {
        // A TextEditor inside a ScrollView sizes itself unpredictably, which left the bottom of the comment
        // box unreachable. A hidden Text with the same content sets the height; the editor is an overlay,
        // so it never takes part in layout. Past maxHeight the editor scrolls on its own.
        let _ = looks
        let shown = current
        let _ = (typed.latest = shown)
        let full = Self.fillsBox(shown, maxHeight: maxHeight)
        Text(full || shown.isEmpty ? " " : shown).font(.body)
            .lineLimit(Self.sizingLines(maxHeight))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(minHeight: full ? maxHeight : minHeight, maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)  // ignore whatever height the page proposes
            .hidden()
            .overlay {
                Editor(binding: editorText, update: update(for: shown))
                    .equatable()
                    // Runs when anything around it changes: the zoom, the appearance, the window's key state. TextEditor
                    // then writes its text into the text view, on macOS 27 without asking for it again: what was typed
                    // since was gone (CON-641). A new value here has `Editor` ask.
                    .transformEnvironment(\.editorSurroundings) { $0 = NSObject() }
                    .focused(focus ?? $ownFocus)
                    .accessibilityLabel(Text(placeholder))
            }
            .padding(Self.rim)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor.opacity(isFocused ? 0.5 : 0), lineWidth: 3)
                    .padding(-1.5)
            )
            .animation(.easeOut(duration: 0.1), value: isFocused)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).foregroundStyle(.tertiary)
                        .padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                        .accessibilityHidden(true)  // the editor's name
                }
            }
            // In front: what SwiftUI draws for the box takes the clicks from a view behind it.
            // And its own pointer: without a style, even none, SwiftUI keeps the arrow over it.
            .overlay(
                BoxView(typed: typed, draft: draft, edited: edited, mirrored: mirrored, rewrapped: rewrapped)
                    .pointerStyle(nil)
            )
            // ⌘V with files or an image on the pasteboard: upload them and link them here, instead of
            // letting the text view paste the file paths.
            .background(
                WindowEventMonitor(mask: .keyDown) { e in
                    guard isFocused else { return e }
                    // `tune`'s switches again, for a text view it missed.
                    if let tv = e.window?.firstResponder as? NSTextView,
                        tv.isAutomaticQuoteSubstitutionEnabled || tv.isAutomaticDashSubstitutionEnabled
                    {
                        tv.isAutomaticQuoteSubstitutionEnabled = false
                        tv.isAutomaticDashSubstitutionEnabled = false
                        tv.isAutomaticTextReplacementEnabled = false
                    }
                    // While the mention list shows, the arrows, ↩ and Tab pick from it; Esc dismisses it.
                    // Arrows carry the function and numeric-pad flags, so only the real modifiers count.
                    let plain = e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                    if !candidates.isEmpty, plain {
                        switch e.keyCode {
                        case 125, 126:
                            highlighted = max(0, min(highlighted + (e.keyCode == 125 ? 1 : -1), candidates.count - 1))
                            Speech.post(candidates[highlighted].displayName)
                            return nil
                        case 36, 48:
                            accept(candidates[highlighted])
                            return nil
                        case 53:
                            candidates = []
                            return nil
                        default: break
                        }
                    }
                    if e.keyCode == 36, plain, let tv = e.window?.firstResponder as? NSTextView,
                        Self.continueList(in: tv)
                    {
                        return nil
                    }
                    guard let uploadImage, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                        e.charactersIgnoringModifiers == "v"
                    else { return e }
                    if let files = PastedImage.readFiles() {
                        for f in files { pasteImage(f, uploadImage) }
                        return nil
                    }
                    guard let image = PastedImage.read() else { return e }
                    pasteImage(image, uploadImage)
                    return nil
                })
    }

    /// ↩ on a list line starts the next item ("- ", "2. ", "- [ ] "); on an empty item it ends the list instead.
    /// Typed through the text view, so ⌘Z takes it back like any other keystroke.
    static func continueList(in tv: NSTextView) -> Bool {
        let s = tv.string as NSString
        let caret = tv.selectedRange()
        guard caret.length == 0 else { return false }
        let lineStart = s.lineRange(for: NSRange(location: caret.location, length: 0)).location
        let line = s.substring(with: NSRange(location: lineStart, length: caret.location - lineStart))
        guard let m = line.firstMatch(of: /^(\s*)(?:([-*+])|(\d+)([.)]))(\s+)(\[[ xX]\]\s+)?(.*)$/) else {
            return false
        }
        if m.7.isEmpty {
            tv.insertText("", replacementRange: NSRange(location: lineStart, length: caret.location - lineStart))
            return true
        }
        let marker: String
        if let bullet = m.2 {
            marker = String(bullet)
        } else {
            guard let digits = m.3, let number = Int(digits), number < Int.max, let suffix = m.4 else { return false }
            marker = "\(number + 1)\(suffix)"
        }
        tv.insertText("\n\(m.1)\(marker)\(m.5)\(m.6 == nil ? "" : "[ ] ")", replacementRange: caret)
        return true
    }

    private func pasteImage(_ image: PastedImage, _ upload: @escaping (Data, String) async throws -> URL) {
        onUse?()
        uploads += 1
        error = nil
        Task { [typed, session = typed.uploadSession] in
            defer { uploads -= 1 }
            do {
                let url = try await upload(image.bytes(), image.name)
                // The attachment is already on its issue. A different editor must not receive the link or focus.
                guard typed.uploadSession == session else { return }
                let link = "[\(image.name)](\(url.absoluteString))"
                if textView != nil, typed.box?.draft === draft {
                    wrap(link, "")
                } else if let tv = draft?.boxes.first {  // as below, and ⌘Z takes it back
                    tv.breakUndoCoalescing()
                    tv.insertText(link, replacementRange: NSRange(location: tv.string.utf16.count, length: 0))
                } else {  // Its author has moved on: the keyboard stays where it is now (CON-496).
                    handOver(typed)
                    text += link
                }
            } catch {
                guard typed.uploadSession == session else { return }
                self.error = String(localized: "Couldn't upload the image: \(error.localizedDescription)")
            }
        }
    }

    private func accept(_ user: JiraUser) {
        let text = current
        guard let r = text.range(of: "@" + typed.query, options: .backwards, range: text.startIndex..<range.lowerBound)
        else { return }
        mentions[user.displayName] = user.accountId  // before the text change, so onChange knows the name is complete
        // Mid-text, a space already after the caret ends the name.
        let inserted = "@\(user.displayName)" + (text[r.upperBound...].first == " " ? "" : " ")
        candidates = []
        typed.query = ""
        // The caret goes past the name.
        replace(r, with: inserted, selecting: inserted.count..<inserted.count)
    }
}

extension EnvironmentValues {
    /// Another one whenever anything else here changes: see `Composer.editor`.
    @Entry fileprivate var editorSurroundings: NSObject?
}

/// An image on the general pasteboard with no text alongside, as PNG with a dated name.
struct PastedImage: Sendable {
    enum Source: Sendable {
        case file(URL)
        case png(Data)
        case image(Data)
    }
    let source: Source
    let name: String

    /// Snapshot pasteboard data while the event is ours. File reads and bitmap conversion
    /// happen off the UI thread after the editor has shown the upload indicator.
    @MainActor static func readFiles() -> [PastedImage]? {
        let urls =
            (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                as? [URL]) ?? []
        return urls.isEmpty ? nil : urls.map { PastedImage(source: .file($0), name: $0.lastPathComponent) }
    }

    @MainActor static func read(from pb: NSPasteboard = .general) -> PastedImage? {
        guard pb.string(forType: .string) == nil else { return nil }
        // The pasteboard advertises a TIFF made on request after a JPEG. Prefer the original bytes.
        let source: Source
        if let png = pb.data(forType: .png) {
            source = .png(png)
        } else if let type = pb.types?.first(where: { NSImage.imageTypes.contains($0.rawValue) }),
            let data = pb.data(forType: type)
        {
            source = .image(data)
        } else {
            return nil
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return PastedImage(source: source, name: String(localized: "Pasted image \(f.string(from: .now)).png"))
    }

    /// Of the bytes in hand, for a tile until the upload answers; the original image's before it becomes a PNG.
    var size: Int {
        switch source {
        case .file(let url): (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        case .png(let data), .image(let data): data.count
        }
    }

    func bytes() async throws -> Data {
        if case .png(let data) = source { return data }
        return try await Task.detached(priority: .userInitiated) { [source] in
            switch source {
            case .file(let url):
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            case .png(let data): return data
            case .image(let data):
                let bitmap =
                    NSBitmapImageRep(data: data)
                    ?? NSImage(data: data)?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }
                guard let png = bitmap?.representation(using: .png, properties: [:])
                else { throw CocoaError(.fileReadCorruptFile) }
                return png
            }
        }.value
    }
}

/// Lays children out left to right, wrapping like text.
struct Wrap: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: width == .infinity ? maxX : width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct Chip: View {
    let text: String
    var onRemove: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 4) {
            Text(text)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Remove \(text)")
            }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: .capsule)
    }
}

/// Searchable list of people assignable to an issue or within a project, or of people already at hand.
struct PeoplePicker: View {
    enum Scope {
        case issue(String)
        case project(String)
        /// Searched on this Mac: the Assignee chip's people, picked to filter by rather than to assign.
        case people([JiraUser])
    }
    let scope: Scope
    let current: JiraUser?
    var onPick: (JiraUser?) -> Void
    @Environment(\.jira) private var jira
    @State private var query = ""
    @State private var users: [JiraUser] = []
    /// The row ↓ and ↑ walked to, which ↩ picks.
    @State private var highlighted: Int?

    /// "Assign to me" stands in for my own row, so I am not listed twice. A filter has no assigning: I am a row there.
    private var me: JiraUser? {
        if case .people = scope { return nil }
        return jira?.me.flatMap { $0.accountId == current?.accountId ? nil : $0 }
    }
    /// The current assignee leads, as Jira's search for the issue lists them, so the project's list the picker opens
    /// with reads the same as the issue's own when it lands, and no row moves.
    private var others: [JiraUser] {
        let rest = users.filter { $0.accountId != me?.accountId }
        guard query.isEmpty, let current, current.accountId != me?.accountId else { return rest }
        return [current] + rest.filter { $0.accountId != current.accountId }
    }
    /// Rows on offer, as what each picks: me, nobody (Unassigned), and the matches.
    private var picks: [JiraUser?] { (me.map { [$0] } ?? []) + (current != nil ? [nil] : []) + others }

    var body: some View {
        VStack(spacing: 8) {
            namedField("Search people", text: $query).textFieldStyle(.roundedBorder)
                .onKeyPress(.downArrow) { highlighted.step(1, count: picks.count) }
                .onKeyPress(.upArrow) { highlighted.step(-1, count: picks.count) }
                .onSubmit {
                    if let h = highlighted, picks.indices.contains(h) {
                        onPick(picks[h])
                    } else if !query.isEmpty, let u = others.first {
                        onPick(u)  // the best match, as Spotlight's ↩
                    }
                }
            ScrollViewReader { proxy in
                ScrollView {
                    // Lazy: an empty search lists the whole project, up to a thousand people.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let me {
                            row(0) {
                                onPick(me)
                            } label: {
                                Label("Assign to me", systemImage: "person.fill.checkmark")
                            }
                            .id(me.id)
                        }
                        if current != nil {
                            row(me == nil ? 0 : 1) {
                                onPick(nil)
                            } label: {
                                Label("Unassigned", systemImage: "person.slash")
                            }
                            .id("")
                        }
                        let lead = picks.count - others.count
                        ForEach(Array(others.enumerated()), id: \.element.id) { i, u in
                            row(lead + i) {
                                onPick(u)
                            } label: {
                                Avatar(user: u, size: 20).accessibilityHidden(true)
                                Text(u.displayName)
                                Spacer()
                                if u.accountId == current?.accountId {
                                    Image(systemName: "checkmark").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                // By the pick's own id, the one ForEach gives its row: an index as each row's id kept the lazy stack
                // drawing the rows from before a search, whatever Jira answered (CON-311).
                .onChange(of: highlighted) {
                    guard let h = highlighted, picks.indices.contains(h) else { return }
                    proxy.scrollTo(picks[h]?.id ?? "")
                    // The highlight is not keyboard focus, which stays in the field: VoiceOver is told the row.
                    Speech.post(picks[h]?.displayName ?? String(localized: "Unassigned"))
                }
            }
            // The list's height follows its rows, since a popover sizes itself to its content and a scroll view has
            // no height of its own.
            .frame(height: min(320, CGFloat(max(picks.count, 1)) * 32))
        }
        .padding(10)
        .frame(width: 280)
        .task(id: query) {
            if case .people(let all) = scope {
                users = Self.matching(all, query)
                return
            }
            guard let st = jira else { return }
            let (c, q) = (st.client, query)
            let name: String
            let fetch: @Sendable () async throws -> [JiraUser]
            switch scope {
            case .people: return  // searched above, with no site to ask
            case .issue(let key):
                // Kept per project, which the issue page warms: an issue opened for the first time opens full, and its
                // own list corrects that behind.
                name = "assignable-\(key.prefix { $0 != "-" })"
                fetch = { try await c.assignableUsers(key, query: q) }
            case .project(let key):
                name = "assignable-\(key)"
                fetch = { try await c.assignableUsers(project: key, query: q) }
            }
            if q.isEmpty {
                // The list a picker opens with comes from the cache and corrects itself behind; typing searches the site.
                let (now, fresh) = st.memo(name, fetch: fetch)
                if let now { users = now }
                if let list = await fresh.value, query.isEmpty { users = list }
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = try? await fetch()
            if !Task.isCancelled { users = found ?? [] }  // more typing cancelled it: the next answer comes (CON-323)
        }
        .onChange(of: users) { highlighted = nil }  // the rows under it changed
    }

    /// The people whose name or email has the typed text, in the list's order. At most 200: on a site of thousands
    /// every keystroke would lay out them all, and a few letters more find anyone.
    static func matching(_ all: [JiraUser], _ query: String) -> [JiraUser] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let found = all.lazy.filter {
            q.isEmpty || $0.displayName.localizedStandardContains(q)
                || $0.emailAddress?.localizedStandardContains(q) == true
        }
        return Array(found.prefix(200))
    }

    /// One pick, the full width of the popover, with no list box around it.
    private func row<V: View>(_ index: Int, _ action: @escaping () -> Void, @ViewBuilder label: () -> V) -> some View {
        Button(action: action) {
            HStack(spacing: 8) { label() }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    index == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 6)
                )
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
