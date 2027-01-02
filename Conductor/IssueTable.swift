import AppKit
import SwiftUI

// The issue list's table in AppKit, under the SwiftUI around it (chips, toolbar, search, overlays). SwiftUI's List
// built every row of a page as the page landed, a stall of 50–100 ms under a reader scrolling, and every restored row
// in the launch's first layout. This outline view, the kind the List is made of, sets up only the rows in and around
// the window and measures the others in one row view kept for it, so every row is at its height from the start; each
// row hosts the SwiftUI the List drew, selection block and separator included.

struct IssueTable: NSViewRepresentable {
    /// What sits under the rows: the spinner while the next page loads, or Recently Viewed's caption.
    enum Footer: Equatable { case spinner, caption }

    let rows: [DisplayRow]
    let footer: Footer?
    @Binding var selection: Set<IssueTarget>
    /// The chip strip's height: SwiftUI's inset over the table, which AppKit does not know of (the toolbar's and the
    /// sidebar's it does).
    let chips: CGFloat
    /// Row `i`'s content, as the list's state has it.
    let content: (Int) -> ListRowView
    let session: Session
    /// The context menu over these issues: the selection under the pointer, else the row under it.
    let menu: (Set<IssueTarget>) -> NSMenu?
    /// Double-click and ↩: the issues move to windows of their own.
    let open: (Set<IssueTarget>) -> Void
    /// A key the list acts on before the table (the arrows, Space); true when it did.
    let key: (NSEvent) -> Bool
    /// The last issue row has come on screen, by id.
    let lastShown: (String) -> Void
    /// Every row of the list is here: End lands on the last one.
    var complete = true
    /// Rows still to come while the list loads, by the server's count: the table keeps room for them under its rows,
    /// so the scroller keeps its size as their pages land, as Mail's does. 0 with none, or no count.
    var toCome = 0
    /// End is waiting for the rest of the list: the table stays at its end, on the spinner, until every row is in.
    var pinEnd = false
    /// Search text is still changing. The rows that leave the screen can wait to be measured.
    var waitingForSearch = false
    /// End pressed before every row was here (true), or a key or a scroll since then (false).
    var waitForEnd: (Bool) -> Void = { _ in }
    /// Which list the rows are of: another list's rows open on that list's place (see `ScrollMemory`), and this one's
    /// place is kept.
    var list: ListKey?
    /// The list pulled down past its top (see `PullToRefresh`).
    var refresh: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = IssueOutline()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ListColumn"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        // As SwiftUI's inset list sets its table up.
        outline.style = .inset
        outline.rowSizeStyle = .custom
        outline.rowHeight = IssueTable.estimate
        outline.intercellSpacing = NSSize(width: 17, height: 0)
        outline.indentationPerLevel = 0
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.headerView = nil
        outline.backgroundColor = .controlBackgroundColor
        outline.selectionHighlightStyle = .none  // the rows paint theirs
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsTypeSelect = false  // letters are shortcuts here, not a jump to a row
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.doubleClicked)
        outline.coordinator = context.coordinator
        context.coordinator.outline = outline

        let sv = NSScrollView()
        sv.documentView = outline
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.drawsBackground = true
        sv.backgroundColor = .controlBackgroundColor
        sv.horizontalScrollElasticity = .none
        sv.verticalScrollElasticity = .allowed
        sv.verticalLineScroll = 24
        sv.clipsToBounds = true
        context.coordinator.watch(sv)
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.keepPlace(whenZoomingTo: context.environment.interfaceScale)
        context.coordinator.pixels = context.environment.displayScale
        // The list's two paces: a fold's, and the 0.35 s glide of rows that changed places.
        let animation = context.transaction.animation
        // The chips join the safe area, so AppKit's insets and the pocket under the toolbar take them in.
        if sv.additionalSafeAreaInsets.top != chips { sv.additionalSafeAreaInsets.top = chips }
        let fold = animation == .snappy(duration: 0.25)
        // With Reduce Motion a fold is still known by its pace, but its rows are in place at once.
        let still = animation == nil || Motion.reduced
        context.coordinator.update(self, duration: still ? nil : fold ? 0.25 : 0.35, fold: fold)
    }

    /// Whatever it is given, as the List took. Asked, SwiftUI measured the scroll view through Auto Layout on every
    /// page that landed.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 10, height: 10))
    }

    /// Start at a single-line issue’s height so most rows can enter without a table height correction.
    static let estimate: CGFloat = 56
}

/// Where the reader left each list, by `ListKey`, so that it opens there again: the first row in sight and the two
/// under it, each with how far below the top of the rows' area its own top was, or the list's end; none at its top.
/// In the defaults, the last 50 lists, the one shown last first: a relaunch opens on the same rows too.
enum ScrollMemory {
    struct Place: Codable, Sendable {
        var list: ListKey
        var anchors: [IssueTable.Coordinator.Anchor]
        /// Past the rows the list's first pages hold: its first frame needs the whole list.
        var deep: Bool
    }
    private static let key = "listPlaces"
    @MainActor private static var places = stored()

    nonisolated static func stored(in defaults: UserDefaults = .conductor) -> [Place] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Place].self, from: $0) } ?? []
    }
    @MainActor static func forget(account id: UUID, defaults: UserDefaults) {
        let current = defaults === UserDefaults.conductor ? places : stored(in: defaults)
        let kept = current.filter { !$0.list.accounts.contains(id) }
        guard kept.count != current.count else { return }
        if defaults === UserDefaults.conductor { places = kept }
        defaults.set(try? JSONEncoder().encode(kept), forKey: key)
    }
    @MainActor static func place(_ list: ListKey) -> Place? { places.first { $0.list == list } }
    @MainActor static func keep(_ place: Place) {
        places = Array(([place] + places.filter { $0.list != place.list }).prefix(50))
        UserDefaults.conductor.set(try? JSONEncoder().encode(places), forKey: key)
    }
}

/// One table row's SwiftUI: the selection block and the separator the list drew, under the row's content, inset as
/// an inset list insets its rows.
struct TableCell: View, Equatable {
    enum Content: Equatable {
        case issue(ListRowView)
        case spinner
        case caption
    }
    let content: Content
    /// The line under the row. The list drew none under a selected row or over one.
    let separator: Bool
    let session: Session
    /// Pixels to a point where the table is, the zoom included: text takes whole pixels. Out of the window a row does
    /// not know them, and measured there at a zoom it came out a point short of what it takes in the window.
    var pixels: CGFloat = 1

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.content == b.content && a.separator == b.separator && a.session === b.session && a.pixels == b.pixels
    }

    var body: some View {
        Group {
            switch content {
            case .issue(let row):
                // A filtered subtask's parent label can be left out of the rasterized row when the label first appears.
                if row.pending || row.toggle != nil || row.d.parentCrumb != nil || row.draftCount > 0 {
                    row
                } else {
                    // The selected icon's backing extends 2 pt into the leading margin.
                    // Give it room in the bitmap without moving the row's content.
                    row.padding(.leading, 2).drawingGroup().padding(.leading, -2)
                }
            case .spinner:
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
            case .caption:
                // Jira's history only records issues opened on the web; nothing Conductor does can add to it.
                Text(
                    "Jira keeps this list from the issues you open on the web. Issues opened in Conductor don't count."
                )
                .font(.caption).foregroundStyle(.tertiary).padding(.vertical, 8)
            }
        }
        .labelStyle(ListRowLabelStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4).padding(.horizontal, 16)
        .background(alignment: .bottom) {
            if separator, case .issue(let row) = content {
                // From the summary to the row's end, as the list's separators ran.
                Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
                    .padding(.leading, 42 + row.d.indentation).padding(.trailing, 16)
            }
        }
        .background {
            if case .issue(let row) = content {
                let opens = row.expanded && !row.d.children.isEmpty
                if row.d.depth > 0 || opens {
                    IssueBranches(continues: row.d.continues, opens: opens)
                        .stroke(
                            row.emphasized ? Color.selectionText.opacity(0.7) : Color.primary.opacity(0.24),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .background {
            if case .issue(let row) = content { row.selectionBlock }
        }
        .environment(session).environment(\.displayScale, pixels)
    }
}

/// Each row draws its own section of the tree, so branches follow the row through
/// folding, sorting and reuse. The elbow lines up with the icon even on a wrapped title.
private struct IssueBranches: Shape {
    let continues: [Bool]
    let opens: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX + 24  // 16 pt cell padding and half the icon
        let y = rect.minY + 18  // 8 pt padding, 2 pt icon offset and half the icon
        for (i, more) in continues.enumerated() {
            if more {
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            if i + 1 == continues.count {
                path.move(to: CGPoint(x: x, y: more ? y - 9 : rect.minY))
                if !more { path.addLine(to: CGPoint(x: x, y: y - 9)) }
                path.addQuadCurve(to: CGPoint(x: x + 9, y: y), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + 12, y: y))
            }
            x += DisplayRow.indent
        }
        if opens {
            path.move(to: CGPoint(x: x, y: y + 12))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        return path
    }
}

/// A label as a List row lays it out: the icon centred in a column of its own, the title a fixed step after it.
private struct ListRowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.frame(width: 16)
            configuration.title
        }
    }
}

/// Offscreen issue rows have two lines of content (the summary itself wraps once).
/// Ask SwiftUI for the shared dimensions once, then fit each summary without building
/// the row's images, controls, tooltips and selection. Visible rows still lay themselves out.
@MainActor final class IssueRowSizer {
    private enum Part: View {
        case title(String)
        case day(String)
        case badge(Status)
        case site
        case parent(IssueRef)

        var body: some View {
            switch self {
            case .title(let summary): Text(summary).lineLimit(2)
            case .day(let label): Text(label).font(.caption).fixedSize()
            case .badge(let status): StatusPill(status: status).fixedSize()
            case .site: SiteBadge(name: "M", color: .primary, tips: false).fixedSize()
            case .parent(let parent): IssueRow.parentLabel(parent).labelStyle(ListRowLabelStyle())
            }
        }
    }

    /// `part` at the table's pixels (see `TableCell.pixels`).
    private struct Scaled: View {
        let part: Part
        let pixels: CGFloat
        var body: some View { part.environment(\.displayScale, pixels) }
    }

    private let pixels: CGFloat
    private let host: NSHostingController<Scaled>
    private var parentHeight: CGFloat?
    private var days = [String: CGFloat]()
    private var badges = [String: CGFloat]()
    private lazy var one = size(.title("M")).height
    private lazy var two = size(.title("M\nM")).height
    private lazy var siteHeight = size(.site).height
    private let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]

    init(pixels: CGFloat) {
        self.pixels = pixels
        host = NSHostingController(rootView: Scaled(part: .title(""), pixels: pixels))
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        host.safeAreaRegions = []
        _ = host.view
    }

    private func size(_ part: Part, width: CGFloat = .greatestFiniteMagnitude) -> NSSize {
        host.rootView = Scaled(part: part, pixels: pixels)
        return host.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
    }

    func height(_ row: ListRowView, width: CGFloat) -> CGFloat {
        let issue = row.d.row.issue
        // TableCell insets, type icon and gap, then the spacer after the summary in IssueRow.
        var room = width - 32 - 16 - 10 - 8 - row.d.indentation
        if let date = row.sort.date(of: issue) {
            let label = relativeDay(date)
            if days[label] == nil { days[label] = size(.day(label)).width }
            room -= 8 + days[label]!
        }
        let status = issue.fields.status
        if badges[status.name] == nil { badges[status.name] = size(.badge(status)).height }
        // The account ticket can be taller than the status and avatar. A point short drops a whole summary line.
        var base = 16 + 5 + max(18, badges[status.name]!, row.site ? siteHeight : 0)
        if let parent = row.d.parentCrumb {
            if parentHeight == nil { parentHeight = size(.parent(parent)).height }
            base += 5 + parentHeight!
        }
        let text = issue.fields.summary
        // An internal line break always fills both lines, even before wrapping.
        if text.utf8.contains(10), text.last?.isWhitespace == false { return base + two }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let natural = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        // Let SwiftUI decide trailing whitespace and marginal fits, including fractional widths.
        if text.isEmpty || abs(natural - room) < 1 || text.last?.isWhitespace == true
            || text.rangeOfCharacter(from: .newlines) != nil
        {
            return base + size(.title(text), width: max(1, room)).height
        }
        return base + (natural < room ? one : two)
    }
}

/// The table's row: its SwiftUI, clipped to the row as the List's rows were. The same graph measures the row and
/// draws it, so a row is set up once.
final class IssueTableRow: NSTableRowView {
    private var host: NSHostingController<TableCell>?
    /// The row the view shows, by id: only that row's cell goes on it again, but where the table takes it.
    private(set) var rowID: String?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Set up with `cell`, row `id`'s: a row view never reaches the table without its content.
    func show(_ cell: TableCell, id: String) {
        rowID = id
        if let host {
            // A search edit sends every visible row back here. Only changed content needs
            // layout now. A resize or a move into the window has its own pass below.
            guard host.rootView != cell else { return }
            host.rootView = cell
        } else {
            let h = NSHostingController(rootView: cell)
            h.sizingOptions = []
            h.sceneBridgingOptions = []
            // A row under the toolbar is still a row: its content stays put.
            h.safeAreaRegions = []
            box.frame = bounds
            h.view.frame = bounds
            box.addSubview(h.view)
            addSubview(box)
            host = h
        }
        settle()
    }

    /// Lay out the detached hosting view at its actual frame before AppKit adds it.
    func prepare(at rect: NSRect) {
        frame = rect
        host?.view.layoutSubtreeIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard box.frame != bounds else { return }
        box.frame = bounds
        host?.view.frame = bounds
        settle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        settle()
    }

    /// In a window, the row's SwiftUI is laid out at once. Left to the window's layout pass, a change made after this
    /// frame's pass waited for the next: the frame drew the row as it had been, or empty.
    private func settle() {
        if window != nil { host?.view.layoutSubtreeIfNeeded() }
    }
    private let box = HostBox()

    // VoiceOver stops on AppKit's cell before it reaches the SwiftUI button inside it. The cell takes both the
    // row's action names and its custom actions, so returning accessibilityCustomActions here lists each twice.
    private var issue: ListRowView? {
        guard case .issue(let row) = host?.rootView.content else { return nil }
        return row
    }

    private static let copyKey = NSAccessibility.Action(rawValue: "AXCopyKey")
    private static let fold = NSAccessibility.Action(rawValue: "AXFold")
    private static let resume = NSAccessibility.Action(rawValue: "AXResumeDraft")

    override func accessibilityActionNames() -> [NSAccessibility.Action] {
        MainActor.assumeIsolated {
            guard let issue else { return [] }
            var actions: [NSAccessibility.Action] = [.press, .showMenu, Self.copyKey]
            if issue.toggle != nil { actions.append(Self.fold) }
            if issue.draftCount > 0 { actions.append(Self.resume) }
            return actions
        }
    }

    override func accessibilityActionDescription(_ action: NSAccessibility.Action) -> String? {
        MainActor.assumeIsolated {
            switch action {
            case Self.copyKey: String(localized: "Copy Key")
            case Self.fold: issue.map { String(localized: $0.foldTitle) }
            case Self.resume: String(localized: "Resume Draft")
            default: action.description
            }
        }
    }

    override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
        MainActor.assumeIsolated {
            guard let issue else { return }
            switch action {
            case Self.copyKey: copyToPasteboard(issue.d.row.issue.key)
            case Self.fold: issue.toggle?()
            case Self.resume: issue.resume?()
            default: break
            }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let issue else { return false }
        IssueWindows.open(issue.d.row.target)
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let outline = superview as? IssueOutline else { return false }
        return outline.showMenu(at: outline.row(for: self))
    }

    /// Holds the row's SwiftUI and hands VoiceOver its elements, as the List's cells did: the hosting view alone is a
    /// group to step into in every row.
    private final class HostBox: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            // On Sequoia the hosting view consumes the click that brings the list forward. Let AppKit's row
            // handle that press, through the responder chain, and keep SwiftUI's controls in the active window.
            if #unavailable(macOS 26) {
                if window?.isKeyWindow == false, NSApp.currentEvent?.type == .leftMouseDown { return self }
            }
            return hit
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityChildren() -> [Any]? { subviews.first?.accessibilityChildren() }
    }
    /// The row's height at `width`, as set up last.
    func height(width: CGFloat) -> CGFloat {
        host?.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude)).height ?? 0
    }

    // The cell draws the separator and the selection.
    override func drawSeparator(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
}

final class IssueOutline: NSOutlineView {
    weak var coordinator: IssueTable.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { coordinator?.attach() } else { coordinator?.stopMeasuring() }
    }

    /// The room under the last row it last tiled with (see `Coordinator.reserve`): blank, below the spinner.
    private(set) var reserved: CGFloat = 0

    // The table's height takes the rows still to come in, so the scroller stands for the whole list from its first
    // page. Up to the last row's end plus the room, never on top of the height already there: a tile that kept it
    // adds nothing again.
    override func tile() {
        super.tile()
        reserved = coordinator?.reserve ?? 0
        guard reserved > 0, numberOfRows > 0 else { return }
        let end = rect(ofRow: numberOfRows - 1).maxY + reserved
        if frame.height < end { setFrameSize(NSSize(width: frame.width, height: end)) }
    }

    // The rows AppKit sets up around the window are measured first.
    override func prepareContent(in rect: NSRect) {
        coordinator?.measureVisible(rect)
        super.prepareContent(in: rect)
    }

    override func scrollToEndOfDocument(_ sender: Any?) {
        if coordinator?.toEnd() == true { return }
        super.scrollToEndOfDocument(sender)
    }

    override func keyDown(with e: NSEvent) {
        if coordinator?.key(e) == true { return }
        super.keyDown(with: e)
    }

    /// ↓ and ↑ with the list in front are the list's at once. Passed on, AppKit asks the menu bar for a key equivalent
    /// before it sends the key down, and the menus fill again for the question: 2 to 3 ms of each step, and nothing in
    /// the app is bound to a bare arrow.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        // Not from inside its own key down: an arrow the table has no use for (no rows) goes up to the window, which
        // asks for a key equivalent once more, and answered here again that went round until AppKit gave up (a crash).
        guard !stepping, e.type == .keyDown, e.keyCode == 125 || e.keyCode == 126, window?.firstResponder === self,
            e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return super.performKeyEquivalent(with: e) }
        stepping = true
        defer { stepping = false }
        keyDown(with: e)
        return true
    }
    private var stepping = false

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let m = coordinator?.menu(at: row) else { return nil }
        menu = m
        // AppKit's own: it rings the row under the pointer while the menu is open.
        return super.menu(for: event)
    }

    @objc func copy(_ sender: Any?) { coordinator?.copyKeys() }

    // To VoiceOver, as the List was: a list, whose menu opens on the selection.
    override func accessibilityRoleDescription() -> String? { NSAccessibility.Role.list.description(with: nil) }
    override func accessibilityPerformShowMenu() -> Bool {
        showMenu(at: selectedRow)
    }

    func showMenu(at row: Int) -> Bool {
        guard row >= 0, let m = coordinator?.menu(at: row) else { return false }
        let r = rect(ofRow: row)
        return m.popUp(positioning: nil, at: NSPoint(x: r.midX, y: r.midY), in: self)
    }
}

extension IssueTable {
    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        /// A row's item: the outline view keeps its rows by item, so one object per row id for as long as it shows.
        final class Item {
            let id: String
            init(_ id: String) { self.id = id }
        }

        /// What a row's height depends on beside the width and what all rows share (`layout`): the summary's lines, the
        /// date beside it (any change Jira makes moves `updated`; viewing an issue moves only `lastViewed`), the
        /// parent's line over it, the nesting. None of the selection. Not the whole issue: comparing every row's took
        /// 11 ms a pass on a list of 2,500.
        struct RowKey: Equatable {
            var summary = ""
            var updated: Date?
            var viewed: Date?
            var created: Date?
            var due: String?
            var crumb = false
            var depth = 0
            var folds = false
            /// The row measured, not compared: a `ListRow` never changes, so the same one at the same depth and folds
            /// has the same key, and `holds` stops there without building one for every row of every sweep.
            var row: ListRow?

            static func == (a: Self, b: Self) -> Bool {
                a.due == b.due && a.created == b.created
                    && (a.summary, a.updated, a.viewed, a.crumb, a.depth, a.folds)
                        == (b.summary, b.updated, b.viewed, b.crumb, b.depth, b.folds)
            }
        }

        var parent: IssueTable?
        weak var outline: IssueOutline?
        private var items: [Item] = [] { didSet { index = nil } }
        /// Each row's index by id: the outline view's own lookup goes through every row. Made when first asked for
        /// after the rows change: a change of a hundred steps made it a hundred times.
        private var rowOf: [String: Int] {
            if let index { return index }
            let made = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            index = made
            return made
        }
        private var index: [String: Int]?
        private var byID: [String: Item] = [:]
        /// Row heights by row id: what they depend on and the width they were measured at. One measured at another
        /// width, or for older content, stands in until the row is measured again; one not measured yet has no key
        /// and stands at `standIn`, as it was when the table first asked.
        var heights: [String: (key: RowKey?, width: CGFloat, height: CGFloat)] = [:]
        /// The height the table has of each row, the one it was given last: a row measured since keeps it until `note`
        /// tells the table. Given the new one whenever it asked again, the table took heights in without moving the
        /// window for them or growing to hold them, and the last rows hung below the list's end.
        private var told: [String: CGFloat] = [:]
        /// The sum and count of the measured heights in `heights`, for `standIn`.
        private var measuredSum: CGFloat = 0
        private var measuredCount = 0
        /// What every row's height depends on: the account tag, the date the order shows and `pixels`.
        private var layout: [AnyHashable] = []
        /// See `TableCell.pixels`.
        var pixels: CGFloat = 1 {
            didSet { if pixels != oldValue { issueSizer = nil } }
        }
        /// The table is being changed from here: its selection callbacks are not the user's.
        private var applying = false
        /// The table is in its window. Before that it has no rows: AppKit laid out every row that fitted at the
        /// estimate, at a width the window's insets then changed, and set up all 31 of them for nothing.
        private var attached = false

        func attach() {
            guard let outline else { return }
            if attached { return measureRest() }
            attached = true
            applying = true
            outline.reloadData()
            askAll()
            applying = false
            if opening, parent?.rows.isEmpty == false { open(items.map(\.id)) }
            measureVisible()
            measureRest()
            if let p = parent {
                applying = true
                outline.selectRowIndexes(selected(p), byExtendingSelection: false)
                applying = false
            }
        }

        /// The selection's rows, found by id: a pass over every row for each arrow press took milliseconds on a long
        /// list.
        private func selected(_ p: IssueTable) -> IndexSet {
            IndexSet(p.selection.compactMap { rowOf["\($0.accountID)|\($0.key)"] }.filter { $0 < p.rows.count })
        }
        private var spare: [IssueTableRow] = []
        /// Rows set up and measured ahead of the table asking for them, by row id.
        private var prepared: [String: IssueTableRow] = [:]
        /// During an animated `apply`, the frames rows near the window had before it, by row id.
        private var before: [String: NSRect] = [:]
        /// Measures rows the table does not show: one row view takes each in turn.
        private lazy var sizer = IssueTableRow()
        private var issueSizer: IssueRowSizer?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        /// The clip view's moves and size changes bring rows on screen: they are measured before the table lays out.
        func watch(_ sv: NSScrollView) {
            pull = PullToRefresh(sv) { [weak self] in self?.parent?.refresh() }
            let clip = sv.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                observers.append(
                    NotificationCenter.default.addObserver(forName: name, object: clip, queue: nil) { [weak self] _ in
                        MainActor.assumeIsolated { self?.clipChanged() }
                    })
            }
            // A scroll of the reader's own lets End go, and a waiting End.
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification, object: sv, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.pinnedToEnd = false
                        self?.offEnd = false
                        if let p = self?.parent, p.pinEnd { p.waitForEnd(false) }
                    }
                })
        }

        // MARK: Rows

        private func cell(_ i: Int) -> TableCell? {
            guard let p = parent else { return nil }
            if i < p.rows.count {
                let line = Self.separates(i, of: p.rows.count) { p.selection.contains(p.rows[$0].row.target) }
                return TableCell(content: .issue(p.content(i)), separator: line, session: p.session, pixels: pixels)
            }
            guard i == p.rows.count, let f = p.footer else { return nil }
            return TableCell(
                content: f == .spinner ? .spinner : .caption, separator: false, session: p.session, pixels: pixels)
        }

        /// The line under row `i` of `count` issue rows, as the List drew it: none at a selected row or over one, and
        /// none under the last, whether the table ends there or a footer (whose own lines were hidden) follows.
        nonisolated static func separates(_ i: Int, of count: Int, selected: (Int) -> Bool) -> Bool {
            i + 1 < count && !selected(i) && !selected(i + 1)
        }

        /// A local edit can replace the row's data without changing any position or height. Keep
        /// measuring offscreen rows where the sweep is, even while the user is making more edits.
        nonisolated static func sameLayout(_ rows: [DisplayRow], _ old: [DisplayRow]) -> Bool {
            guard old.count == rows.count else { return false }
            if rows == old { return true }
            for i in rows.indices {
                let a = rows[i]
                let b = old[i]
                if a.row === b.row, a.depth == b.depth,
                    a.children.isEmpty == b.children.isEmpty
                {
                    continue
                }
                guard a.id == b.id, key(a) == key(b) else { return false }
            }
            return true
        }

        private func ids(_ p: IssueTable) -> [String] {
            p.rows.map(\.id) + (p.footer.map { ["~\($0)"] } ?? [])
        }

        private func rowKey(_ i: Int) -> RowKey {
            guard let p = parent, i < p.rows.count else { return RowKey() }
            return Self.key(p.rows[i])
        }

        nonisolated static func key(_ d: DisplayRow) -> RowKey {
            RowKey(
                summary: d.row.issue.fields.summary, updated: d.row.issue.fields.updated,
                viewed: d.row.issue.fields.lastViewed, created: d.row.issue.fields.created,
                due: d.row.issue.fields.duedate,
                crumb: d.parentCrumb != nil,
                depth: d.depth, folds: !d.children.isEmpty, row: d.row)
        }

        /// What every row's height depends on (`layout`): the account tag, and the field the order is by, which picks the
        /// date at the row's end and how it reads. Not the direction: flipped, the rows are the same rows, and every one
        /// measured again (all visible rows at once, the rest between frames) for heights that cannot have changed.
        nonisolated static func layout(site: Bool, sort: ListFilters.Sort) -> [AnyHashable] { [site, sort.field] }

        private var pull: PullToRefresh?
        /// The list the rows are of (see `IssueTable.list`).
        private var rowsOf: ListKey?
        private var listTurn = 0
        /// The list's first rows are still to come: they open on its place (see `open`).
        private var opening = true
        /// The rows and footer the last update had.
        private var lastRows: (rows: [DisplayRow], footer: Footer?)?
        /// The list has been whole since it was opened: a window near its end holds on to the end. Before, its end is
        /// only where the rows so far stop.
        private var settled = false

        private var scale: CGFloat = 1

        /// AppKit changes the inset under the toolbar when the table scales. Hold
        /// the first visible row relative to the chips as the column reflows.
        func keepPlace(whenZoomingTo next: CGFloat) {
            guard next != scale else { return }
            scale = next
            guard !opening, let scroll = outline?.enclosingScrollView else { return }
            let place = anchor() ?? .top
            let inset = scroll.contentInsets.top
            let turn = listTurn
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, let scroll, listTurn == turn, scale == next else { return }
                scroll.window?.layoutIfNeeded()
                if case .row(let id, let offset) = place {
                    restore(.row(id, offset - inset + scroll.contentInsets.top))
                } else {
                    restore(place)
                }
            }
        }

        /// `duration`: the change's animation, nil for none. `fold`: a parent's subtasks folding out or in.
        func update(_ p: IssueTable, duration: Double?, fold: Bool = false) {
            if p.list != rowsOf {
                // Another list: the place in this one is kept for its return, before its rows go.
                keep()
                listTurn += 1
                gliding = false
                lastInWindow = nil
                (rowsOf, settled, pinnedToEnd, offEnd, opening) = (p.list, false, false, false, true)
            }
            parent = p
            guard let outline else { return }
            var relaid = false
            if let r = p.rows.first.map({ _ in p.content(0) }),
                case let l = Self.layout(site: r.site, sort: r.sort) + [pixels], l != layout
            {
                layout = l
                heights = heights.mapValues { ($0.key, -1, $0.height) }
                relaid = true
            }
            let same = lastRows.map { p.footer == $0.footer && Self.sameLayout(p.rows, $0.rows) } ?? false
            lastRows = (p.rows, p.footer)
            let new = same ? [] : ids(p)
            applying = true
            defer { applying = false }
            guard attached else {
                if !same { items = new.map(item) }
                return
            }
            if opening, !p.rows.isEmpty {
                open(same ? items.map(\.id) : new)
            } else if !same, case let k = Self.common(items.map(\.id), new), k < max(items.count, new.count) {
                if !pinnedToEnd, !settled, underWindow(k) {
                    // A page landing under the window: nothing in it or above it moves, so there is no anchor to hold,
                    // no glide to see and no row to measure ahead, and the rows above stay out of every pass (a
                    // dozen passes over every row, each page, while the reader scrolled on).
                    apply(new, duration: nil, anchor: nil, from: k)
                } else {
                    // The window holds on to its rows, or to the end, as rows come, go and move around it; End before
                    // the list was whole stays on the spinner at the end and lands on the last row with the rest.
                    // A fold opens downwards, under its parent: at the list's end the window held on to the end, and the
                    // subtasks pushed their parent and every row over it up and out of the window. It holds on to
                    // its first row, as anywhere else in the list; folded in again, the document ends where it did.
                    // From then on too, until the reader scrolls or presses a key: one subtask folded out leaves the
                    // window within a row of the end, and the next rows measured took it there.
                    if fold {
                        (pinnedToEnd, offEnd) = (false, true)
                        if p.pinEnd { p.waitForEnd(false) }
                    }
                    // A second reorder can come from Jira after the local sort. Tahoe's table may keep an old row
                    // in view during that reorder, so explicitly hold the top when the reader was there.
                    let a = atTop && !pinnedToEnd ? .top : anchor(keeping: new)
                    // Rows that change places out of sight go in at once: animated, the window glided with them to
                    // stay on its anchor, never quite in step.
                    let seen = !items.isEmpty && shown(items.map(\.id), on: a) != shown(new, on: a)
                    measureBefore(new, anchor: a)
                    apply(new, duration: seen ? duration : nil, anchor: a, from: k)
                }
            }
            if p.complete { settled = true }
            // The count landed, or End let go, with the same rows: the room under them follows.
            if outline.reserved != reserve { outline.tile() }
            // Each view its own row's cell: the views include a removed row's, fading out under a row number that is
            // another row's now, and it drew that row's content.
            outline.enumerateAvailableRowViews { view, row in
                guard let view = view as? IssueTableRow, items.indices.contains(row), view.rowID == items[row].id,
                    let c = cell(row)
                else { return }
                view.show(c, id: items[row].id)
            }
            measureVisible()
            // The rows off screen once a fold or a glide has run, so that telling the table their heights does not retile
            // it mid-animation. Only for what moves heights: started again on every update (an arrow press, the count,
            // the last row shown), the sweep went through every row again, 2 ms a frame.
            if !same || relaid || outline.bounds.width != measuredWidth { measureRest(after: duration) }
            let want = selected(p)
            if outline.selectedRowIndexes != want { outline.selectRowIndexes(want, byExtendingSelection: false) }
        }

        /// A list's first rows, `new`: on its place as the reader left it (see `ScrollMemory`), else at its top, in the
        /// pass that brings them, so no frame shows another place first. The rows above stand at the stand-in until
        /// measured, the window held on the row meanwhile. Before the window's first layout the rows only go in: the
        /// place needs the table's width.
        private func open(_ new: [String]) {
            guard let outline, outline.window != nil, outline.bounds.width > 0 else {
                if new != items.map(\.id) { apply(new, duration: nil, anchor: nil) }
                return
            }
            var place = rowsOf.flatMap(ScrollMemory.place).flatMap { Self.restored($0.anchors, in: new) } ?? .top
            if case .row(let id, let offset) = place, let sv = outline.enclosingScrollView {
                place = .row(id, offset + sv.contentInsets.top)
            }
            opening = false
            pinnedToEnd = place == .end
            measureBefore(new, anchor: place)
            if new != items.map(\.id) { apply(new, duration: nil, anchor: place) }
            restore(place)
            // Again once the rows in the window are measured: near the end, their stand-ins cut the place short.
            restore(place)
            // A plain clip scroll does not cancel the old list's animated bounds change. Replace
            // that animation at the restored position, even when both lists have the same rows.
            if let sv = outline.enclosingScrollView {
                sv.glide(to: sv.contentView.bounds.minY, animated: false)
            }
            // A list come back to is as it was left, its selected row in the window or out of it.
            if !Returning.list { revealSelection() }
            Returning.list = false
            keepSoon()  // the list shown last is the first place (see `Session.prepare`)
        }

        /// The one selected row, out of the window as the list opens (another order of the same list put it 2,000 pt
        /// down, CON-266), glides into view with room around it, as ↓ brings a row in (`IssueListView.step`) and as
        /// Mail keeps the selected message in sight. The window then holds it, not the end it opened on.
        private func revealSelection() {
            guard let p = parent, p.selection.count == 1, let t = p.selection.first, let outline,
                let sv = outline.enclosingScrollView, case let id = "\(t.accountID)|\(t.key)", let i = rowOf[id],
                i < p.rows.count
            else { return }
            let (row, clip) = (outline.rect(ofRow: i), outline.convert(sv.contentView.bounds, from: sv.contentView))
            guard row.minY < clip.minY + sv.contentInsets.top || row.maxY > clip.maxY else { return }
            pinnedToEnd = false
            sv.reveal(
                { [weak self, listTurn] in
                    guard let self, self.listTurn == listTurn, let outline = self.outline, let j = self.rowOf[id]
                    else { return nil }
                    return sv.contentView.convert(outline.rect(ofRow: j), from: outline)
                }, room: 12, animated: true)
        }

        /// `keep`, once the window has stood still a moment. One request out at a time, put off to the last move's
        /// moment: cancelled and asked anew on every scroll step, it went through the run loop's timers twice a frame.
        private func keepSoon() {
            keepAt = CACurrentMediaTime() + 0.3
            guard !keepAsked else { return }
            keepAsked = true
            perform(#selector(keepDue), with: nil, afterDelay: 0.3)
        }
        private var keepAt: CFTimeInterval = 0
        private var keepAsked = false
        @objc private func keepDue() {
            let wait = keepAt - CACurrentMediaTime()
            guard wait <= 0.01 else { return perform(#selector(keepDue), with: nil, afterDelay: wait) }
            keepAsked = false
            keep()
        }

        /// Keeps the place the window stands on (see `ScrollMemory`): the first row in sight and the two under it with
        /// their tops' offsets, the end, or none at the top. Once the window has stood still a moment, and as the list is
        /// left.
        @objc private func keep() {
            guard attached, !opening, let list = rowsOf, !list.typed, let p = parent, let outline,
                list.accounts.allSatisfy({ p.session.state($0) != nil }),
                let sv = outline.enclosingScrollView, !items.isEmpty
            else { return }
            let clip = outline.convert(sv.contentView.bounds, from: sv.contentView)
            var (anchors, k): ([Anchor], Int) = ([], p.rows.count)
            switch anchor() {
            case .end?: anchors = [.end]
            case .row(let id, _)?:
                guard let i = rowOf[id] else { break }
                // Below the top of the rows' area, under the toolbar and chips: after a launch's first layout the
                // chips' height joins it, and the scroll view keeps the rows where they are under it.
                (anchors, k) = (
                    stride(from: i, to: min(i + 3, p.rows.count), by: 1).map {
                        .row(items[$0].id, outline.rect(ofRow: $0).minY - clip.minY - sv.contentInsets.top)
                    }, i
                )
            default: break
            }
            // A fold can hide a whole page, and a late epic can move to the top with a recent child.
            let deep = !anchors.isEmpty && (k >= 45 || p.rows.prefix(k + 1).contains { !$0.children.isEmpty })
            ScrollMemory.keep(.init(list: list, anchors: anchors, deep: deep))
        }

        /// Takes the table to `new` in place: rows that stay keep their views and heights, and a row that moved glides
        /// to its new place when the change is animated, as the List's did. The data source follows each step, and the
        /// window goes back on `anchor` with the rows, over the same animation. The first `k` rows are the table's
        /// already.
        private func apply(_ new: [String], duration: Double?, anchor: Anchor?, from k: Int = 0) {
            guard let outline else { return }
            let old = items.map(\.id)
            // Hundreds of rows changing places (a whole list sorted anew) go in at once: step by step, each move cost
            // a pass over the rows, the table's and ours.
            guard let steps = Self.steps(from: old, to: new, moves: 100) else {
                items = new.map(item)
                outline.reloadData()
                askAll()
                // The rows reordered wholesale: keep either edge; elsewhere the window stays at its offset.
                if anchor == .end || anchor == .top { restore(anchor) }
                return forget(keeping: new)
            }
            let gone: NSTableView.AnimationOptions = duration == nil ? [] : [.effectFade, .slideUp]
            let come: NSTableView.AnimationOptions = duration == nil ? [] : [.effectFade, .slideDown]
            // Where the rows within a screen of the window stand now: one the change brings into the window glides
            // from there (see `rowViewForItem`).
            if duration != nil, let clip = outline.enclosingScrollView?.contentView {
                let near = outline.rows(
                    in: outline.convert(clip.bounds, from: clip).insetBy(dx: 0, dy: -clip.bounds.height))
                before = Dictionary(
                    (near.location..<min(NSMaxRange(near), items.count)).map {
                        (items[$0].id, outline.rect(ofRow: $0))
                    },
                    uniquingKeysWith: { a, _ in a })
            }
            defer { before = [:] }
            let from = outline.enclosingScrollView?.contentView.bounds.minY
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = duration ?? 0
            outline.beginUpdates()
            for step in steps {
                switch step {
                case .remove(let rows):
                    items = items.indices.filter { !rows.contains($0) }.map { items[$0] }
                    outline.removeItems(at: rows, inParent: nil, withAnimation: gone)
                case .move(let from, let to)
                where before[items[from].id]?.intersects(outline.visibleRect) == true
                    && outline.rect(ofRow: from).minY - outline.rect(ofRow: to).minY > outline.visibleRect.height:
                    // A row in sight that passes more than a screen of rows (edited far down, it sorts to the top)
                    // leaves its place while the rows above glide into it, and goes in there unseen: moved, its view
                    // had nowhere in sight to glide to and was gone after one torn frame (CON-253). A row stepping up a
                    // few places still glides, as does each row that one coming down from far above passes, one place
                    // up.
                    let row = items.remove(at: from)
                    outline.removeItems(at: [from], inParent: nil, withAnimation: Self.leaving(gone))
                    items.insert(row, at: to)
                    outline.insertItems(at: [to], inParent: nil, withAnimation: come)
                case .move(let from, let to):
                    items.insert(items.remove(at: from), at: to)
                    outline.moveItem(at: from, inParent: nil, to: to, inParent: nil)
                case .insert(let rows):
                    items.insert(contentsOf: new[rows].map(item), at: rows.lowerBound)
                    outline.insertItems(at: IndexSet(integersIn: rows), inParent: nil, withAnimation: come)
                }
            }
            outline.endUpdates()
            askAll(from: k)
            restore(anchor, animated: duration != nil, from: from)
            NSAnimationContext.endGrouping()
            forget(keeping: new, from: k, last: old)
        }

        /// Has the table ask for the heights of the rows it has not asked for yet, from row `k` (the rows above it it
        /// has). Until it asks, it lays a row out at an estimate of its own, and whenever it asked (a change to the
        /// rows, a scroll) every row below moved: the rows above the window, the window with them.
        private func askAll(from k: Int = 0) {
            guard let outline else { return }
            for i in k..<items.count where told[items[i].id] == nil { _ = outline.rect(ofRow: i) }
        }

        /// Lets the rows not in `new` go: their items, heights and views set aside. Past row `k`, of the rows `last`
        /// (the table's before the change) had there: the rows above are the same in both.
        private func forget(keeping new: [String], from k: Int = 0, last: [String] = []) {
            let keep = Set(new[k...])
            for id in k == 0 ? Array(byID.keys) : Array(last[k...]) where !keep.contains(id) {
                byID[id] = nil
                told[id] = nil
                if let old = heights.removeValue(forKey: id), old.key != nil {
                    measuredSum -= old.height
                    measuredCount -= 1
                }
                if let v = prepared.removeValue(forKey: id), spare.count < 40 { spare.append(v) }
            }
        }

        /// How a row in sight that leaves for a place more than a screen up goes, of `gone`, a removed row's: with no
        /// effect. Faded and slid, its view stayed half seen for the glide, over the row under it ('QA-42 To Do' through
        /// 'QA-41 To Do') and behind the rows coming down over it (CON-303); the rows above, opaque, glide into its
        /// place and close it.
        nonisolated static func leaving(_ gone: NSTableView.AnimationOptions) -> NSTableView.AnimationOptions {
            gone.subtracting([.effectFade, .slideUp, .slideDown, .slideLeft, .slideRight])
        }

        /// One change to the rows; each counts its rows as the steps before it left them.
        enum Step: Equatable {
            case remove(IndexSet)
            case move(Int, Int)
            case insert(Range<Int>)
        }

        /// What takes the rows `old` to `new`: the rows `new` lacks go at once, then in `new`'s order each row that stays
        /// moves to its place and each run of new rows goes in at once, a page landing as one insert. Nil past `limit`
        /// moves. The rows both start with are left out of every set: a page landing under thousands hashed them all.
        nonisolated static func steps(from old: [String], to new: [String], moves limit: Int = .max) -> [Step]? {
            let p = common(old, new)
            let keep = Set(new[p...])
            var steps: [Step] = []
            let removed = IndexSet(old.indices.dropFirst(p).filter { !keep.contains(old[$0]) })
            if !removed.isEmpty { steps.append(.remove(removed)) }
            var rows = Array(old[..<p]) + old[p...].filter(keep.contains)
            let staying = Set(rows[p...])
            var (j, moves) = (p, 0)
            while j < new.count {
                if j < rows.count, rows[j] == new[j] {
                    j += 1
                } else if staying.contains(new[j]), let k = rows[j...].firstIndex(of: new[j]) {
                    moves += 1
                    guard moves <= limit else { return nil }
                    rows.insert(rows.remove(at: k), at: j)
                    steps.append(.move(k, j))
                    j += 1
                } else {
                    var end = j + 1
                    while end < new.count, !staying.contains(new[end]) { end += 1 }
                    rows.insert(contentsOf: new[j..<end], at: j)
                    steps.append(.insert(j..<end))
                    j = end
                }
            }
            return steps
        }

        /// How many rows `a` and `b` start with alike.
        nonisolated static func common(_ a: [String], _ b: [String]) -> Int {
            var k = 0
            while k < min(a.count, b.count), a[k] == b[k] { k += 1 }
            return k
        }

        private func item(_ id: String) -> Item {
            if let it = byID[id] { return it }
            let it = Item(id)
            byID[id] = it
            return it
        }

        // MARK: Heights

        // Every row is at its height from the moment it goes in: the rows that will be in the window are measured, in
        // views kept for when the table asks for them, before the table takes them, and every other row right after
        // (after the animation, for a fold or a glide), in one row view kept for measuring, so End, the scroller and
        // the window's place among the rows are exact.
        // A row is measured again when its content or the column's width changes: in the window at once, the others
        // once a resize stops. A row measured above the window moves the window with it, so nothing on screen moves.

        private var measuring = false
        private var again = false
        /// Ids measured since the table was last told.
        private var fresh: Set<String> = []
        /// The column's width as every row was last measured at.
        private var measuredWidth: CGFloat = 0

        private var lastTop: CGFloat?
        private var preparingRow = false
        private var inset: CGFloat = 0

        private func clipChanged() {
            if !adjusting {
                moved = CACurrentMediaTime()
                if let top = outline?.visibleRect.minY {
                    if let lastTop, lastTop != top { prepareNext(down: top > lastTop) }
                    lastTop = top
                }
            }
            // The window's first layout gives the table its width: the rows that came before it open now.
            if opening, attached, parent?.rows.isEmpty == false { open(items.map(\.id)) }
            // The toolbar and the chips take their heights after a launch's first rows, and the scroll view keeps the
            // rows where they are under them: a list opened on its end stood short of it by that much (CON-509).
            if let top = outline?.enclosingScrollView?.contentInsets.top, top != inset {
                inset = top
                if pinnedToEnd { restore(.end) }
            }
            measureVisible()
            keepSoon()
            // The column or the window resized: the rows off screen once it stops, not at every step of the drag.
            if let outline, outline.bounds.width != measuredWidth { measureRest(after: 0.1) }
        }

        /// Reuse the same measured row when it enters the window. Even at a known height,
        /// constructing its SwiftUI content in the scroll callback can cost a frame.
        private func prepareNext(down: Bool) {
            guard !preparingRow, !applying, !measuring, attached else { return }
            preparingRow = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1))
                guard let self else { return }
                preparingRow = false
                guard !applying, !measuring, before.isEmpty, let outline, outline.window != nil else { return }
                let visible = outline.rows(in: outline.visibleRect)
                guard visible.length > 0 else { return }
                let i = down ? NSMaxRange(visible) : visible.location - 1
                guard items.indices.contains(i), outline.bounds.width > 0 else { return }
                let id = items[i].id
                guard prepared[id] == nil, outline.rowView(atRow: i, makeIfNecessary: false) == nil else { return }
                measuring = true
                defer { measuring = false }
                let width = outline.bounds.width
                if holds(i, id, width), let cell = cell(i) {
                    let view = spare.popLast() ?? IssueTableRow()
                    view.show(cell, id: id)
                    view.prepare(at: outline.rect(ofRow: i))
                    prepared[id] = view
                } else {
                    take(i, id, width, keep: true)
                    note()
                }
            }
        }

        // A list loaded whole runs to thousands of rows, and measuring all of them at once (about 0.25 ms a row) held
        // the main thread for a second: past the window its rows are measured a few at a time between frames, while
        // nothing scrolls, and a row not measured yet stands at the mean of those that are, given once, so the
        // scroller and End are close from the start and exact once every row is measured.

        /// When the clip view last moved but for `note`'s own moves: a scroll under way leaves the frame its time.
        private var moved: CFTimeInterval = 0
        private var adjusting = false
        private var idle: CADisplayLink?
        /// The idle pass waits until then: a fold's or a glide's end, a resize's pause.
        private var idleFrom: CFTimeInterval = 0
        /// The idle pass goes from the row at the window's top down, then on from the top, `idleSeen` rows so far.
        private var idleStart = 0
        private var idleSeen = 0
        /// When the sweep last told the table what it measured (see `idleTick`).
        private var idleNoted: CFTimeInterval = 0

        /// What a row not measured yet stands at: the mean of the rows measured so far, in whole points (rows are 56 or
        /// 72 high); the List's estimate before any is.
        private var standIn: CGFloat {
            guard measuredCount > 0 else { return IssueTable.estimate }
            return (measuredSum / CGFloat(measuredCount)).rounded()
        }

        /// Keeps row `id`'s measure, and the sum the stand-in comes from.
        func record(_ id: String, _ key: RowKey, _ width: CGFloat, _ height: CGFloat) {
            if let old = heights[id], old.key != nil {
                measuredSum -= old.height
                measuredCount -= 1
            }
            heights[id] = (key, width, height)
            measuredSum += height
            measuredCount += 1
        }

        /// A display link retains its target. A table removed during the sweep
        /// may never get another frame in which to release it (CON-334).
        func stopMeasuring() {
            idle?.invalidate()
            idle = nil
        }

        /// The rows not measured for their content at the column's width, between frames (after `delay`, for a fold, a
        /// glide or a resize).
        private func measureRest(after delay: TimeInterval? = nil) {
            guard let outline, outline.window != nil, let clip = outline.enclosingScrollView?.contentView else {
                return
            }
            idleFrom = CACurrentMediaTime() + (delay ?? 0)
            idleStart = max(0, outline.row(at: NSPoint(x: outline.bounds.midX, y: clip.bounds.minY)))
            idleSeen = 0
            guard idle == nil else { return }
            idle = outline.displayLink(target: self, selector: #selector(idleTick))
            idle?.add(to: .main, forMode: .common)
        }

        /// Up to 2 ms of rows a frame, while the window is still.
        @objc private func idleTick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            guard parent?.waitingForSearch != true, attached, !measuring, now >= idleFrom, now - moved > 0.15,
                let outline, outline.window != nil, outline.bounds.width > 0
            else { return }
            let width = outline.bounds.width
            if width != measuredWidth {
                measuredWidth = width
                idleSeen = 0
            }
            measuring = true
            while idleSeen < items.count, CACurrentMediaTime() - now < 0.002 {
                let i = (idleStart + idleSeen) % items.count
                idleSeen += 1
                if !holds(i, items[i].id, width) { take(i, items[i].id, width, keep: false) }
            }
            measuring = false
            // The table hears four times a second, and at the end: told after every frame's rows, it laid itself out
            // and drew again each frame of the sweep, which cost as much as the measuring. A scroll meanwhile tells
            // it of them all with its own rows.
            guard idleSeen >= items.count || now - idleNoted >= 0.25 else { return }
            idleNoted = now
            note()
            if idleSeen >= items.count { stopMeasuring() }
        }

        /// The last screenful measured now, from the bottom up, so the end of the list is where the rows end.
        private func measureEnd() {
            guard let outline, let clip = outline.enclosingScrollView?.contentView, outline.window != nil,
                outline.bounds.width > 0
            else { return }
            let width = outline.bounds.width
            var (i, h) = (items.count - 1, CGFloat(0))
            while i >= 0, h < clip.bounds.height + 100 {
                let id = items[i].id
                h += holds(i, id, width) ? heights[id]!.height : take(i, id, width, keep: false)
                i -= 1
            }
            note()
        }

        /// The end of the list, its last screenful measured, over a glide: rows passed on the way are measured as they
        /// show, which moves the end, so where the glide lands it goes to the end again. The window stays on the end
        /// from then on (see `anchor`).
        private func scrollToEnd() {
            guard let sv = outline?.enclosingScrollView else { return }
            (pinnedToEnd, offEnd) = (true, false)
            outline?.tile()  // the room for rows to come goes: the end is the spinner's
            measureEnd()
            gliding = true
            sv.glide(to: .greatestFiniteMagnitude) { [weak self, listTurn] in
                guard let self, self.listTurn == listTurn, let sv = self.outline?.enclosingScrollView else { return }
                self.gliding = false
                guard self.pinnedToEnd else { return }
                self.measureEnd()
                sv.glide(to: .greatestFiniteMagnitude, animated: false)
            }
        }
        /// End was pressed, and nothing the reader did since took the window off the end.
        private var pinnedToEnd = false
        /// A fold at the list's end left the window on its rows, not on the end (see `update`), and nothing the reader
        /// did since.
        private var offEnd = false
        /// Room under the rows for those still to come (`IssueTable.toCome`), each at the stand-in, as the table tiles.
        /// None while End holds the window: it waits on the spinner at the rows' end, not on blank space below it.
        var reserve: CGFloat { pinnedToEnd ? 0 : CGFloat(parent?.toCome ?? 0) * standIn }
        /// End's glide is under way: it lands on the end itself.
        private var gliding = false

        /// End: the list's last row, flush with the bottom. Before every row is in, the spinner under the rows shows
        /// and the table stays on it until the last row is in, then lands there.
        func toEnd() -> Bool {
            guard let p = parent else { return false }
            if !p.complete { p.waitForEnd(true) }
            scrollToEnd()
            return true
        }

        /// A key in the table before anything else takes it: End as `toEnd`; any other but a command (⌘R refreshes)
        /// lets End go, and a waiting End.
        func endKey(_ e: NSEvent) -> Bool {
            guard e.keyCode == 119, e.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty else {
                if e.modifierFlags.contains(.command) { return false }
                (pinnedToEnd, offEnd) = (false, false)
                if let p = parent, p.pinEnd { p.waitForEnd(false) }
                return false
            }
            return toEnd()
        }

        // MARK: Anchoring

        // Rows change height (measured in the window, between frames past it) and come, go and move (a refresh, an
        // edit) above the window as well as in it. The clip view keeps its place in the document, so each of those
        // moved what the window shows: the window holds on to a row instead, or to the end, in the same pass.

        /// What the window holds on to while the rows change under it.
        enum Anchor: Equatable, Codable {
            /// The last row flush with the bottom.
            case end
            /// This row's top this far below the clip view's top.
            case row(String, CGFloat)
            /// The list's top: a list opened with no place kept.
            case top
        }

        /// The anchor of a window over `clip` (the clip view's bounds in the table's coordinates; the rows start
        /// `inset` below its top) on a document `height` high, `visible` its rows in order with their frames: the end
        /// once End was pressed (`pinned`) or, on a list whole since it opened (`settled`), within a row of the
        /// bottom; none at the top, where rows that come in above push the others down, as in Mail, nor while every
        /// row fits; else the first row under the inset.
        nonisolated static func anchor(
            clip: NSRect, inset: CGFloat, height: CGFloat, pinned: Bool, settled: Bool = true,
            visible: [(id: String, frame: NSRect)]
        ) -> Anchor? {
            guard height > clip.height else { return nil }
            if pinned || settled && clip.maxY >= height - (visible.last?.frame.height ?? 0) { return .end }
            guard clip.minY > -inset + 0.5, let first = visible.first(where: { $0.frame.maxY > clip.minY + inset })
            else { return nil }
            return .row(first.id, first.frame.minY - clip.minY)
        }

        /// Where the clip view's top goes to hold `anchor` once the rows changed: the row's top less its offset (`frame`
        /// gives the row's frame by id, nil once it is gone), or the end of a document `height` high; within the
        /// document, as the clip view keeps it.
        nonisolated static func origin(
            for anchor: Anchor, frame: (String) -> NSRect?, height: CGFloat, clip: CGFloat, inset: CGFloat
        ) -> CGFloat? {
            let y: CGFloat
            switch anchor {
            case .end: y = height - clip
            case .row(let id, let offset):
                guard let f = frame(id) else { return nil }
                y = f.minY - offset
            case .top: y = -inset
            }
            return min(max(y, -inset), max(-inset, height - clip))
        }

        /// Where a list opens on its place (`ScrollMemory`), its rows `new`: the first row of the place `new` still has
        /// with the next one it has right under it (an issue that moved since takes the window nowhere), else the
        /// last one it has; the end; nil without a place or any of its rows, for the top.
        nonisolated static func restored(_ place: [Anchor], in new: [String]) -> Anchor? {
            if place.first == .end { return .end }
            let found = place.compactMap { a -> (anchor: Anchor, at: Int)? in
                guard case .row(let id, _) = a, let i = new.firstIndex(of: id) else { return nil }
                return (a, i)
            }
            return found.indices.first { $0 + 1 == found.count || found[$0 + 1].at == found[$0].at + 1 }
                .map { found[$0].anchor }
        }

        /// Of the rows `old[range]`, those that keep their place in `new`: between the same rows as before, of the rows
        /// both have. A row that moved (an edit took it to the top) is no row to hold the window on, nor are the two
        /// it left. When none does, those `new` has.
        nonisolated static func staying(_ range: Range<Int>, of old: [String], in new: [String]) -> Set<String> {
            let at = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let had = Set(old)
            func next(_ rows: [String], _ i: Int, _ step: Int, _ has: (String) -> Bool) -> String? {
                var j = i + step
                while rows.indices.contains(j), !has(rows[j]) { j += step }
                return rows.indices.contains(j) ? rows[j] : nil
            }
            let kept = range.filter { at[old[$0]] != nil }
            let stay = kept.filter { i in
                [-1, 1].allSatisfy { next(old, i, $0) { at[$0] != nil } == next(new, at[old[i]]!, $0, had.contains) }
            }
            return Set((stay.isEmpty ? kept : stay).map { old[$0] })
        }

        /// The table's margins over its first row and under its last, as they were before the rows last changed.
        private var margins: (top: CGFloat, bottom: CGFloat) = (0, 0)

        private var atTop: Bool {
            guard let sv = outline?.enclosingScrollView else { return false }
            return sv.contentView.bounds.minY <= -sv.contentInsets.top + 0.5
        }

        /// The anchor as the window stands, of the rows that keep their places in `new` (see `staying`; all of them when
        /// nil), and of those the ones still at the same row when there are any: an edit that sends a row from the
        /// window to the top shifts the rows it passes and leaves the rows under it where they were, so those hold the
        /// window, the rows above the edited one glide down into its place and nothing else moves. Held on the top row,
        /// the window followed the shift, the edited row's place stayed a hole and every row under it glided up
        /// (CON-253). Rows come in above the window (a page, a refresh) leave none at its row: any that kept its place.
        private func anchor(keeping new: [String]? = nil) -> Anchor? {
            guard let outline, let sv = outline.enclosingScrollView, !items.isEmpty else { return nil }
            let n = outline.numberOfRows
            if n > 0 { margins = (outline.rect(ofRow: 0).minY, outline.frame.height - outline.rect(ofRow: n - 1).maxY) }
            let clip = outline.convert(sv.contentView.bounds, from: sv.contentView)
            let range = outline.rows(in: clip)
            let rows = range.location..<min(NSMaxRange(range), items.count)
            let keep = new.map { new in
                let stay = Self.staying(rows, of: items.map(\.id), in: new)
                let still = stay.filter { id in rowOf[id].map { $0 < new.count && new[$0] == id } == true }
                return still.isEmpty ? stay : still
            }
            let visible = rows.compactMap { i -> (id: String, frame: NSRect)? in
                guard keep?.contains(items[i].id) ?? true else { return nil }
                return (items[i].id, outline.rect(ofRow: i))
            }
            return Self.anchor(
                clip: clip, inset: sv.contentInsets.top, height: outline.frame.height, pinned: pinnedToEnd,
                settled: settled && !offEnd, visible: visible)
        }

        /// Row `k` starts under the window: the rows in it and above it are the first `k`.
        private func underWindow(_ k: Int) -> Bool {
            guard k > 0, let outline, let sv = outline.enclosingScrollView else { return false }
            return outline.rect(ofRow: k - 1).maxY >= outline.convert(sv.contentView.bounds, from: sv.contentView).maxY
        }

        /// The rows of `order` in the window once it stands on `anchor` (at the top without one), by the rows' heights.
        private func shown(_ order: [String], on anchor: Anchor?) -> [String] {
            guard let sv = outline?.enclosingScrollView else { return [] }
            let rows = order.map { told[$0] ?? heights[$0]?.height ?? standIn }
            let clip = sv.contentView.bounds.height
            let top: CGFloat
            switch anchor {
            case .end?: top = rows.reduce(margins.top + margins.bottom, +) - clip
            case .row(let id, let offset)?:
                guard let k = order.firstIndex(of: id) else { return [] }
                top = rows[..<k].reduce(margins.top, +) - offset
            case .top?, nil: top = -sv.contentInsets.top
            }
            var (y, out) = (margins.top, [String]())
            for (id, h) in zip(order, rows) {
                if y >= top + clip { break }
                if y + h > top { out.append(id) }
                y += h
            }
            return out
        }

        /// Puts the window back on `anchor` once the rows changed: at once, or over the change's own animation, so a
        /// row gliding off to the top takes nothing on screen with it. End's own glide lands on the end itself.
        /// `from`: where the clip view stood before an animated change.
        private func restore(_ anchor: Anchor?, animated: Bool = false, from: CGFloat? = nil) {
            guard let anchor, anchor != .end || !gliding, let outline, let sv = outline.enclosingScrollView else {
                return
            }
            let clip = sv.contentView
            outline.tile()  // the table's height as the rows now are, or the clip view stops at the old one
            // A row gone near the list's end leaves the table shorter, and the clip view comes up to its new end in
            // that frame: every row above the gap jumped down a row, then the rows under it glided up. The table's
            // layer starts as far up as the clip view came and glides down with the rows, so those above the gap
            // come down into it and those under it stand still. On the rows' own clock: the clip view's animator
            // runs on another, and the rows under the gap shook by a few points.
            if animated, let from, case let d = from - clip.bounds.minY, d != 0 {
                let glide = CABasicAnimation(keyPath: "transform.translation.y")
                glide.fromValue = -d
                glide.toValue = 0
                glide.duration = NSAnimationContext.current.duration
                glide.timingFunction =
                    NSAnimationContext.current.timingFunction ?? CAMediaTimingFunction(name: .default)
                outline.layer?.add(glide, forKey: "end")
            }
            var height = outline.frame.height
            var frame = { (id: String) in self.rowOf[id].map(outline.rect(ofRow:)) }
            if animated {
                // While rows animate, the table's geometry runs from the old one to the new: the new one is the rows'
                // heights, between the margins the table had.
                let rows = items.map { told[$0.id] ?? heights[$0.id]?.height ?? standIn }
                height = margins.top + rows.reduce(0, +) + margins.bottom
                frame = { id in
                    self.rowOf[id].map { i in
                        NSRect(
                            x: 0, y: rows[..<i].reduce(self.margins.top, +), width: outline.bounds.width,
                            height: rows[i])
                    }
                }
            }
            guard
                let y = Self.origin(
                    for: anchor, frame: frame, height: height, clip: clip.bounds.height, inset: sv.contentInsets.top),
                y != clip.bounds.minY
            else { return }
            adjusting = true
            if animated {
                clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            } else {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            }
            sv.reflectScrolledClipView(clip)
            adjusting = false
        }

        /// Measures the rows in the window and those the table sets up around it, and `rect` too. New heights move the
        /// clip view, which calls back here: that pass waits for this one, as one more turn.
        func measureVisible(_ rect: NSRect? = nil) {
            guard !measuring else {
                again = true
                return
            }
            measuring = true
            defer { measuring = false }
            for _ in 0..<4 {
                again = false
                guard let outline, let clip = outline.enclosingScrollView?.contentView else { return }
                let vis = outline.convert(clip.bounds, from: clip)
                var r = vis
                // Within two screens of the window: after a jump (End, the scroller dragged) the area set up before
                // is a thousand rows away, and the union of the two measured every row between them.
                let near = vis.insetBy(dx: 0, dy: -2 * vis.height)
                for more in [outline.preparedContentRect, rect ?? .zero] where more.intersects(near) {
                    r = r.union(more.intersection(near))
                }
                measure(r)
                note()
                lastShown(in: vis)
                guard again else { return }
            }
        }

        /// Measures the rows `rect` holds, from the top down, each in place at its new height.
        private func measure(_ rect: NSRect) {
            guard let outline, outline.window != nil, outline.bounds.width > 0, !items.isEmpty else { return }
            let width = outline.bounds.width
            var i = outline.row(at: NSPoint(x: outline.bounds.midX, y: max(rect.minY, 0)))
            if i < 0 { i = rect.minY < outline.rect(ofRow: 0).minY ? 0 : items.count }
            let first = i
            var y = i < items.count ? outline.rect(ofRow: i).minY : .greatestFiniteMagnitude
            while i < items.count, y < rect.maxY {
                let id = items[i].id
                y += holds(i, id, width) ? heights[id]!.height : take(i, id, width, keep: true)
                i += 1
            }
            // Rows set up ahead that the table did not take go back to the spares, but at the list's ends. Most passes,
            // a scroll step's, have none: the ends' bounds are found only when there are.
            guard !prepared.isEmpty else { return }
            let rows = rowOf
            let ends = atEnds()
            for (id, v) in prepared where !((first - 1)...i).contains(rows[id] ?? -2) && !ends(rows[id]) {
                prepared[id] = nil
                if spare.count < 40 { spare.append(v) }
            }
        }

        /// Row `i` is within two screens of the list's top or of its last row: Home and End jump to a screen short of
        /// there (see `glide`) and the table asks for a screen of rows at once. Their views keep their rows (see
        /// `didRemove`), so those come back as they were: as pooled views, each set up anew, the frames after Home
        /// came 45–53 ms apart.
        private func atEnds(_ i: Int?) -> Bool { atEnds()(i) }

        /// `atEnds` for any number of rows, the list's end and the reach found once.
        private func atEnds() -> (Int?) -> Bool {
            guard let outline, let clip = outline.enclosingScrollView?.contentView, !items.isEmpty else {
                return { _ in false }
            }
            let (count, reach) = (items.count, 2 * clip.bounds.height)
            let end = outline.rect(ofRow: count - 1).maxY - reach
            return { i in
                guard let i, i < count else { return false }
                let row = outline.rect(ofRow: i)
                return row.minY < reach || row.maxY > end
            }
        }

        /// Before the table takes `new`: its rows that will be in the window, on `anchor` as `restore` puts it back, by
        /// the heights the table will give them, are measured in views kept for when the table asks for them, so that a
        /// row folded out or gliding in goes in at its height. The others go in at the heights the table knows, the
        /// stand-in for the rest.
        private func measureBefore(_ new: [String], anchor: Anchor?) {
            guard let outline, let clip = outline.enclosingScrollView?.contentView, outline.window != nil,
                outline.bounds.width > 0
            else { return }
            let width = outline.bounds.width
            let height = { (id: String) in self.told[id] ?? self.heights[id]?.height ?? self.standIn }
            var vis = outline.convert(clip.bounds, from: clip)
            // The inset style's margin over the first row, and under the last.
            let margin = items.isEmpty ? 10 : outline.rect(ofRow: 0).minY
            switch anchor {
            case .end?: vis.origin.y = new.reduce(2 * margin) { $0 + height($1) } - vis.height
            case .row(let id, let offset)?:
                if let k = new.firstIndex(of: id) {
                    vis.origin.y = new[..<k].reduce(margin) { $0 + height($1) } - offset
                }
            case .top?: vis.origin.y = -(outline.enclosingScrollView?.contentInsets.top ?? 0)
            case nil: break
            }
            var y = margin
            for (i, id) in new.enumerated() {
                guard y < vis.maxY else { break }
                let h = height(id)
                y += y + h > vis.minY && !holds(i, id, width) ? take(i, id, width, keep: true) : h
            }
        }

        private func holds(_ i: Int, _ id: String, _ width: CGFloat) -> Bool {
            guard let had = heights[id], had.width == width, let key = had.key else { return false }
            // The rows alone, not the whole `IssueTable` with its closures and binding copied for every row of every
            // pass.
            guard let rows = parent?.rows, i < rows.count else { return key == RowKey() }
            let d = rows[i]
            if key.row === d.row, key.depth == d.depth && key.crumb == (d.parentCrumb != nil),
                key.folds == !d.children.isEmpty
            {
                return true
            }
            guard key == Self.key(d) else { return false }
            heights[id]?.key?.row = d.row  // a new row of the same content (a list opened again): found above next time
            return true
        }

        /// Row `i` measured now: in the view the table shows it in; else, with `keep`, in one set aside for when the
        /// table asks for it; else in the sizer.
        @discardableResult private func take(_ i: Int, _ id: String, _ width: CGFloat, keep: Bool) -> CGFloat {
            guard let c = cell(i) else { return heights[id]?.height ?? IssueTable.estimate }
            // The table's view at the row only when it is this row's: mid-change it can be a removed row's.
            let shown = rowOf[id].flatMap { outline?.rowView(atRow: $0, makeIfNecessary: false) as? IssueTableRow }
                .flatMap { $0.rowID == id ? $0 : nil }
            let v = shown ?? (keep ? prepared[id] ?? spare.popLast() ?? IssueTableRow() : sizer)
            let h: CGFloat
            if v === sizer, case .issue(let row) = c.content, !row.d.row.issue.isEpic {
                let issues = issueSizer ?? IssueRowSizer(pixels: pixels)
                issueSizer = issues
                h = issues.height(row, width: width)
            } else {
                v.show(c, id: id)
                if keep, shown == nil { prepared[id] = v }
                h = v.height(width: width)
            }
            record(id, rowKey(i), width, h)
            fresh.insert(id)
            return h
        }

        /// Tells the table the rows measured since it was last told whose heights it has wrong, at once, the window
        /// held on its anchor: a row above it moves nothing on screen, one in it moves what is below it, as the List's
        /// did.
        private func note() {
            guard !fresh.isEmpty, let outline else { return }
            let measured = fresh.compactMap { id in rowOf[id].flatMap { i in heights[id].map { (i, id, $0.height) } } }
            fresh = []
            let changed = Self.changes(measured.map { ($0.0, $0.2) }) { self.told[self.items[$0].id] }
            guard !changed.isEmpty else { return }
            let a = anchor()
            for (i, id, h) in measured where changed.contains(i) { told[id] = h }
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            outline.noteHeightOfRows(withIndexesChanged: changed)
            NSAnimationContext.endGrouping()
            restore(a)
        }

        /// Of the rows measured (row, new height), those the table has at another height (`told`, nil for one it has
        /// not asked for yet): against what the table was given, not the last measure, or a row the table took at the
        /// estimate stayed there.
        nonisolated static func changes(_ measured: [(Int, CGFloat)], told: (Int) -> CGFloat?) -> IndexSet {
            IndexSet(measured.filter { m in told(m.0).map { $0 != m.1 } ?? false }.map(\.0))
        }

        /// The last issue row has come into the window: once each time it does, as the List's row appeared. A window
        /// past it, in the room for rows to come (the scroller dragged there), counts: their pages go on screen.
        private var lastInWindow: String?
        private func lastShown(in vis: NSRect) {
            guard let outline, let p = parent, let last = p.rows.last, let i = rowOf[last.id] else { return }
            let shown = outline.rect(ofRow: i).minY < vis.maxY ? last.id : nil
            if shown != lastInWindow, let shown { p.lastShown(shown) }
            lastInWindow = shown
        }

        /// The row whose cell was shown last as the one under the pointer, by id.
        private var tipped: String?

        /// The pointer rests on row `row`: the row that had the tooltips and this one take their cells again, the
        /// tooltips moved (see `ListRowView.tips`). The others are left be: read by every row, the hover redrew them
        /// all.
        func hover(_ row: Int?) {
            let id = row.flatMap { items.indices.contains($0) ? items[$0].id : nil }
            guard id != tipped, let outline else { return }
            for each in [tipped, id] {
                guard let each, let i = rowOf[each],
                    let view = outline.rowView(atRow: i, makeIfNecessary: false) as? IssueTableRow,
                    view.rowID == each, let c = cell(i)
                else { continue }
                view.show(c, id: each)
            }
            tipped = id
        }

        // MARK: Data source and delegate

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            item == nil && attached ? items.count : 0
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { items[index] }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let id = (item as? Item)?.id else { return IssueTable.estimate }
            if let h = told[id] { return h }
            // Given once: a stand-in that changed when the table asked again moved every row below it.
            let h = heights[id]?.height ?? standIn
            if heights[id] == nil { heights[id] = (nil, -1, h) }
            told[id] = h
            return h
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            nil
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            guard let id = (item as? Item)?.id, let row = rowOf[id], let c = cell(row) else { return nil }
            let view = prepared.removeValue(forKey: id) ?? spare.popLast() ?? IssueTableRow()
            // A view from the pool has no frame, or another row's, and inside an animated change AppKit glides it from
            // there: a row that rows leaving above brought into the window slid down from the list's top. It starts
            // where its row stood, gliding in with the rows around it, else where it lands. Put there at once: the
            // table's own animator calls turn implicit animation on for the change's group, and a frame set plainly
            // in it glided too, from the view's last place.
            let frame = before[id] ?? outlineView.rect(ofRow: row)
            if before.isEmpty, !NSAnimationContext.current.allowsImplicitAnimation {
                // A scroll's row: nothing animates, and a group of its own for each row that comes in is a
                // transaction more per row of every frame.
                view.frame = frame
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    view.frame = frame
                }
            }
            view.show(c, id: id)
            return view
        }

        func outlineView(_ outlineView: NSOutlineView, didRemove rowView: NSTableRowView, forRow row: Int) {
            // A row deleted (-1) during an animated `apply` (`before` is filled then) can still be fading out on screen:
            // its view is not used again, or another row's content came up in it there.
            guard row >= 0 || before.isEmpty, let v = rowView as? IssueTableRow else { return }
            if let id = v.rowID, prepared[id] == nil, atEnds(rowOf[id]) {
                prepared[id] = v
            } else if spare.count < 40 {
                spare.append(v)
            }
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            guard let p = parent, let id = (item as? Item)?.id, let row = rowOf[id] else { return false }
            return row < p.rows.count
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let p = parent, let outline else { return }
            let new = Set(outline.selectedRowIndexes.compactMap { $0 < p.rows.count ? p.rows[$0].row.target : nil })
            if new != p.selection { p.selection = new }
        }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            // Dragged into Slack, a browser or a note, a row is its Jira link; into the Finder, a .webloc by its key
            // and summary, as the List's item provider named it.
            guard let p = parent, let id = (item as? Item)?.id, let row = rowOf[id], row < p.rows.count else {
                return nil
            }
            let r = p.rows[row].row
            let link = NSPasteboardItem()
            link.setString(r.state.client.browseURL(r.issue.key).absoluteString, forType: .URL)
            link.setString(
                "\(r.issue.key) \(r.issue.fields.summary)", forType: NSPasteboard.PasteboardType("public.url-name"))
            return link
        }

        // MARK: Actions

        /// The issues an action on row `i` applies to: the selection when `i` is in it, else the row alone.
        private func targets(at i: Int) -> Set<IssueTarget> {
            guard let p = parent, i < p.rows.count else { return [] }
            let t = p.rows[i].row.target
            return p.selection.contains(t) ? p.selection : [t]
        }

        func menu(at row: Int) -> NSMenu? { parent?.menu(targets(at: row)) }

        @objc func doubleClicked() {
            guard let outline, outline.clickedRow >= 0 else { return }
            let t = targets(at: outline.clickedRow)
            if !t.isEmpty { parent?.open(t) }
        }

        func key(_ e: NSEvent) -> Bool {
            guard let p = parent else { return false }
            if [36, 76].contains(e.keyCode), e.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                if !p.selection.isEmpty { p.open(p.selection) }
                return true
            }
            return p.key(e)
        }

        /// ⌘C with rows selected: their keys, in the list's order.
        func copyKeys() {
            guard let p = parent else { return }
            let keys = p.rows.map(\.row).filter { p.selection.contains($0.target) }.map(\.issue.key)
            guard !keys.isEmpty else { return }
            copyToPasteboard(keys.joined(separator: " "))
        }
    }
}
