import SwiftUI
import Synchronization

// MARK: - Liquid Glass with a Sequoia fallback
//
// Every macOS 26 effect the app uses goes through one of these, so on 26 the app looks exactly as designed and
// on macOS 15 it falls back to the standard control of the day. Nothing else in the app is version-specific.

extension View {
    /// `.glass` / `.glassProminent` on macOS 26; `.bordered` / `.borderedProminent` on Sequoia.
    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }

    /// A glass pane on macOS 26; the regular material on Sequoia.
    @ViewBuilder func glassPane(cornerRadius r: CGFloat) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: .rect(cornerRadius: r))
        } else {
            background(.regularMaterial, in: .rect(cornerRadius: r))
        }
    }

    /// Blurs what scrolls under a transparent toolbar. Sequoia's toolbar has an opaque background already.
    /// `band`: inside a split-view column (the main window's preview) AppKit never activates the scroll view's
    /// pocket, so nothing blurs under the toolbar; there the column draws the window toolbar's band itself, once
    /// content has scrolled under it.
    @ViewBuilder func softScrollEdge(band: Bool? = nil) -> some View {
        if #available(macOS 26, *) {
            if let band {
                scrollEdgeEffectStyle(.soft, for: .top).overlay(alignment: .top) { ToolbarBand(visible: band) }
            } else {
                scrollEdgeEffectStyle(.soft, for: .top)
            }
        } else {
            self
        }
    }

    /// A bottom bar that the system blurs on macOS 26; on Sequoia an inset with the `.bar` backing, so rows
    /// don't scroll through it.
    @ViewBuilder func bottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: .bottom, content: bar)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) { bar().background(.bar) }
        }
    }
}

extension CustomizableToolbarContent {
    /// The issue title sits straight on the toolbar on macOS 26, with no capsule behind it and the buttons pushed
    /// to the trailing end. Sequoia's toolbar draws no capsules and groups by placement on its own.
    @ToolbarContentBuilder func glassTitle() -> some CustomizableToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible)
        } else {
            self
            // Sequoia has no ToolbarSpacer; a Spacer item is its flexible space, and pushes the buttons trailing.
            ToolbarItem(id: "flex") { Spacer() }
        }
    }
}

extension ToolbarContent {
    /// The same for a toolbar that cannot be customized: the issue page's, which comes and goes in the preview column.
    @ToolbarContentBuilder func glassTitle() -> some ToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible)
        } else {
            self
            ToolbarItem { Spacer() }
        }
    }
}

/// The room over a sideways ScrollView at the top of a window. Sequoia stretches one that touches the toolbar up under
/// it and draws the content as far down again, but leaves its AppKit document at the top: whatever is drawn past the
/// document's end takes no clicks (CON-358). A point off the toolbar it is not stretched. None from macOS 26 on.
let toolbarGap: CGFloat = if #available(macOS 26, *) { 0 } else { 1 }

/// Lets neighbouring glass panes blend on macOS 26; plain content on Sequoia.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: spacing) { content } } else { content }
    }
}

/// The window background, so glass panes sit on the system colour in light and dark mode.
struct Backdrop: View {
    var body: some View { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
}

/// One per sign-in. A decode that finishes after sign-out cannot refill a retired cache.
final class ImageCache: Sendable {
    private struct Entries {
        let images = NSCache<NSURL, NSImage>()
        // A failed open for every unfetched avatar on every pass cost 15% of measuring a list row.
        var missing = Set<URL>()
    }
    private let entries = Mutex<Entries?>(Entries())

    func invalidate() { entries.withLock { $0 = nil } }
    func image(for url: URL) -> NSImage? { entries.withLock { $0?.images.object(forKey: url as NSURL) } }
    func store(_ image: NSImage, for url: URL) {
        entries.withLock { $0?.images.setObject(image, forKey: url as NSURL) }
    }
    func didSave(_ url: URL) { entries.withLock { _ = $0?.missing.remove(url) } }

    /// The colour space SwiftUI rasterizes a vector image in: the screen's (the main one's, as `NSScreen` has it).
    /// CoreGraphics answers on any thread; the first call pays for the window server connection.
    static var space: CGColorSpace { CGDisplayCopyColorSpace(CGMainDisplayID()) }

    /// Every size, in points, an icon or avatar is drawn at: list rows, chips, the board, the sidebar, comments.
    private static let sizes: [CGFloat] = [12, 14, 16, 18, 20, 22, 26]
    /// Keep both scales in the same image. A window can move to a display attached after the cache was filled.
    private static let pixels = Set(sizes.flatMap { [Int($0), Int(2 * $0)] })

    /// Jira's SVG icons as bitmaps, rasterized once at each of those sizes and scales the way SwiftUI rasterizes a
    /// vector on every pass (the screen's colour space, half floats): the same pixels, without the work. Nil for
    /// anything else, which `NSImage(data:)` reads as before; a non-square SVG stays a vector.
    static func svg(_ data: Data, space: CGColorSpace = ImageCache.space) -> NSImage? {
        guard data.starts(with: Data("<svg".utf8)) || data.starts(with: Data("<?xml".utf8)),
            let vector = NSImage(data: data), vector.size.width > 0, vector.size.width == vector.size.height
        else { return nil }
        let out = NSImage(size: vector.size)
        for px in pixels {
            let info =
                CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
            guard
                let ctx = CGContext(
                    data: nil, width: px, height: px, bitsPerComponent: 16, bytesPerRow: 0, space: space,
                    bitmapInfo: info)
            else { return vector }
            ctx.scaleBy(x: CGFloat(px) / vector.size.width, y: CGFloat(px) / vector.size.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            vector.draw(in: NSRect(origin: .zero, size: vector.size))
            NSGraphicsContext.restoreGraphicsState()
            guard let cg = ctx.makeImage() else { return vector }
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = vector.size  // one point size for all: NSImage draws the rep whose pixels fit the destination
            out.addRepresentation(rep)
        }
        return out
    }

    /// Memory and disk hits resolve in the first frame, including a comment row's avatar.
    @MainActor static func cached(_ url: URL, account: Account, fit: Bool = false) -> NSImage? {
        let cache = account.images
        if let hit = cache.image(for: url) { return hit }
        guard cache.entries.withLock({ $0?.missing.contains(url) == false }) else { return nil }
        // A thumbnail is much larger than an icon and keeps its vector.
        guard let data = DiskCache.imageDataNow(for: url, account: account),
            let img = (fit ? nil : svg(data)) ?? NSImage(data: data)
        else {
            cache.entries.withLock { _ = $0?.missing.insert(url) }
            return nil
        }
        if LaunchProbe.enabled {
            LaunchProbe.once(
                "img \(url.lastPathComponent) \(data.prefix(4).map { String(format: "%02x", $0) }.joined()) \(data.count)B"
            )
        }
        cache.store(img, for: url)
        return img
    }

    /// Decode the first layout's images in parallel, off the main thread.
    static func warm(_ urls: Set<URL>, account: Account) {
        let (urls, space) = (Array(urls), ImageCache.space)
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            let url = urls[i]
            guard account.images.image(for: url) == nil, let data = DiskCache.imageDataNow(for: url, account: account),
                let img = svg(data, space: space) ?? NSImage(data: data)
            else { return }
            account.images.store(img, for: url)
        }
    }
}

extension AccountState {
    /// Fetch with this sign-in after a cache miss. The client can change while an image downloads or decodes.
    func downloadImage(_ url: URL, maxPixels: Int = 256, icon: Bool = false) async -> NSImage? {
        let client = client
        let account = client.account
        guard accepts(client), let data = try? await client.data(for: reachable(url)) else { return nil }
        var decoded: NSImage?
        if icon { decoded = await Task.detached(priority: .userInitiated) { ImageCache.svg(data) }.value }
        if decoded == nil { decoded = await DiskCache.decodeImage(data, maxPixels: maxPixels) }
        guard let img = decoded, accepts(client) else { return nil }
        DiskCache.saveImage(data, for: url, account: account)
        account.images.store(img, for: url)
        return img
    }
}

/// The owner comes from the row or page. A site can have several signed-in users, and avatars can be on a CDN.
struct RemoteImage: View {
    let url: URL?
    var placeholder: String = "photo"
    /// The whole image inside the frame (a thumbnail) rather than the frame filled with it (an avatar, an icon).
    var fit = false
    @Environment(\.jira) private var jira
    @State private var loaded: (url: URL, owner: ImageCache, image: NSImage)?

    private func image(_ url: URL, account: Account) -> NSImage? {
        if let loaded, loaded.url == url, loaded.owner === account.images { return loaded.image }
        return ImageCache.cached(url, account: account, fit: fit)
    }

    var body: some View {
        if let url, let jira, !jira.account.cacheAccess.isRemoved {
            let account = jira.account
            if let image = image(url, account: account) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill).inactiveDim()
            } else {
                fallback.task(id: url) {
                    if let img = await jira.downloadImage(url, icon: !fit) {
                        loaded = (url, account.images, img)
                    }
                }
                .id(ObjectIdentifier(account.images))
            }
        } else {
            fallback
        }
    }

    /// Cached icons and rows without an icon never need a task when they enter the window.
    private var fallback: some View {
        Image(systemName: placeholder).resizable().scaledToFit().padding(2).foregroundStyle(.tertiary)
    }
}

extension Color {
    static let selectionText = Color(nsColor: .alternateSelectedControlTextColor)
    static let selectionBackground = Color(nsColor: .selectedContentBackgroundColor)
}

struct FilterChipStyle: ViewModifier {
    let active: Bool
    var enabled = true
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        let lit = active && appearsActive && enabled
        content
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(lit ? Color.selectionText : .primary)
            .background(
                lit
                    ? Color.selectionBackground
                    : active
                        ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.primary.opacity(0.07),
                in: .capsule
            )
            .contentShape(.capsule)
    }
}

struct Avatar: View {
    let user: JiraUser?
    var size: CGFloat = 22
    /// The name as a tooltip; a list row has it only under the pointer (see `help(_:tips:)`).
    var tips = true
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Group {
            if let user {
                RemoteImage(url: user.avatar, placeholder: "person.crop.circle.fill")
            } else {
                // Use the selected text colour: the tertiary grey all but vanished on the accent.
                Image(systemName: "person.crop.circle.badge.questionmark").resizable().scaledToFit().foregroundStyle(
                    prominence == .increased ? AnyShapeStyle(Color.selectionText) : AnyShapeStyle(.tertiary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        // A ring on a selected row, so an orange avatar still reads on the orange selection. The symbol has its own.
        .overlay {
            if prominence == .increased, user != nil {
                Circle().stroke(Color.selectionText.opacity(0.9), lineWidth: 1.5)
            }
        }
        .help(Text(user?.displayName ?? String(localized: "Unassigned")), tips: tips)
        .accessibilityLabel(user?.displayName ?? String(localized: "Unassigned"))
    }
}

extension View {
    /// Greys a coloured element while its window is inactive, as the system does with sidebar icons and the
    /// selection. Text stays as it is; pills, badges and every remote image (icons, avatars) lose their colour.
    func inactiveDim() -> some View { modifier(InactiveDim()) }

    /// `help(text)` with `tips` on; off, the text stays for VoiceOver alone, which is the half of `help` that is not
    /// the tooltip. A tooltip costs its view a tracking area that every scroll moves: a list row has them only while
    /// the pointer is over it, or four per row cost a fast scroll a quarter of its frames.
    @ViewBuilder func help(_ text: Text, tips: Bool) -> some View {
        if tips { help(text) } else { accessibilityHint(text) }
    }
}

private struct InactiveDim: ViewModifier {
    @Environment(\.appearsActive) private var active
    func body(content: Content) -> some View { content.grayscale(active ? 0 : 1).opacity(active ? 1 : 0.6) }
}

/// "Today", "Yesterday", "In 3 days", "Next month": whole days from today, in the user's language, as Mail dates
/// its rows. Within two weeks the count is exact; "next week" alone would cover 6 to 13 days.
@MainActor func relativeDay(_ date: Date, now: Date = .now) -> String {
    let cal = Calendar.current
    let day = cal.startOfDay(for: date)
    let today = cal.startOfDay(for: now)
    // Many rows on a page share a day. Keep a bounded set of formatted labels, valid only
    // for the same calendar, time zone, locale and local day.
    let locale = Locale.current
    if dayLabels.today != today || dayLabels.calendar != cal || dayLabels.locale != locale {
        dayLabels = (today, cal, locale, [:])
    }
    if let label = dayLabels.labels[day] { return label }
    let days = cal.dateComponents([.day], from: today, to: day).day ?? 0
    let label: String
    if days == 0 {
        label = String(localized: "Today")
    } else if abs(days) <= 13, abs(days) > 1 {
        label = relativeDayFormatter.localizedString(from: DateComponents(day: days))
    } else {
        label = relativeDayFormatter.localizedString(for: day, relativeTo: today)
    }
    if dayLabels.labels.count >= 512 { dayLabels.labels.removeAll(keepingCapacity: true) }
    dayLabels.labels[day] = label
    return label
}

@MainActor private var dayLabels: (today: Date, calendar: Calendar, locale: Locale, labels: [Date: String]) =
    (.distantPast, .current, .current, [:])

/// When a comment, a change or a Bin entry was made: within today the minutes and hours ("3 hours ago"), on any other
/// day `relativeDay`, so an age reads as the list row says it. `.relative(presentation: .named)` counts calendar weeks
/// and read a change from 9 days back as "2 weeks ago" ("vor 2 Wochen") beside the list's "9 days ago".
@MainActor func relativeTime(_ date: Date, now: Date = ageClock()) -> String {
    Calendar.current.isDate(date, inSameDayAs: now)
        ? relativeDayFormatter.localizedString(for: date, relativeTo: now) : relativeDay(date, now: now)
}

/// `relativeTime` of `date`, which moves on with the clock for as long as it is on screen (CON-515).
struct RelativeTime: View {
    let date: Date
    var body: some View { TimelineView(.everyMinute) { _ in Text(verbatim: relativeTime(date)) } }
}

/// The time ages count to. Only a test sets it.
@MainActor var ageClock: () -> Date = { .now }

@MainActor private let relativeDayFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.dateTimeStyle = .named
    f.unitsStyle = .full
    f.formattingContext = .beginningOfSentence
    return f
}()

extension StatusCategory {
    var color: Color {
        switch key {
        case "done": .green
        case "indeterminate": .blue
        default: .secondary
        }
    }
}

/// A saved account without a cache can still be connecting after the first window opened. Or one that is in, for a page
/// with nothing on this Mac to show while its site does not answer.
struct AccountConnection: View {
    let account: Account
    /// The page's own request was lost, whatever the rest of the site answers.
    var lost = false
    /// What Retry does, other than check the account.
    var retry: (@MainActor () async -> Void)?
    @Environment(Session.self) private var session
    @State private var updatingToken = false
    @State private var retrying = false

    var body: some View {
        let name = session.accountName(account)
        let offline = session.state(account.id).flatMap { Connectivity.shared.failures[$0.host] }
        let own = lost ? URLError(.cannotConnectToHost) : nil
        if let error = session.unreachable[account.id] ?? offline ?? own, !retrying {
            ContentUnavailableView {
                if error.isRejectedSignIn {
                    Label("Sign-in was rejected", systemImage: "person.crop.circle.badge.exclamationmark")
                } else if error.isQuota {
                    Label("Updates are paused", systemImage: "hourglass")
                } else {
                    Label("Couldn’t reach \(name)", systemImage: "wifi.exclamationmark")
                }
            } description: {
                if error.isRejectedSignIn { Text(verbatim: name) } else { Text("Conductor will retry automatically.") }
            } actions: {
                VStack {
                    if error.isRejectedSignIn {
                        Button(account.updateTokenTitle) { updatingToken = true }
                    }
                    Button("Retry") {
                        retrying = true
                        Task {
                            if let retry { await retry() } else { await session.retry(account) }
                            retrying = false
                        }
                    }
                }
            }
            .sheet(isPresented: $updatingToken) { LoginView(isSheet: true, updating: account) }
        } else {
            ProgressView("Connecting to \(name)…")
        }
    }
}

private struct Ticket: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: 4, style: .continuous)
        for x in [rect.minX, rect.maxX] {
            path = path.subtracting(Path(ellipseIn: CGRect(x: x - 2.5, y: rect.midY - 2.5, width: 5, height: 5)))
        }
        return path
    }
}

/// Tickets name accounts. The capsule next to one in a list is the issue status.
struct SiteBadge: View {
    let name: String
    let color: Color
    var tips = true
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let selected = prominence == .increased
        let ink =
            selected
            ? Color.selectionText : color.mix(with: .primary, by: scheme == .light ? 0.35 : 0.38, in: .perceptual)
        Text(verbatim: name)
            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(ink).lineLimit(1)
            .padding(.leading, 15).padding(.trailing, 9).padding(.vertical, 3)
            .overlay(alignment: .leading) {
                Path { path in
                    path.move(to: .zero)
                    path.addLine(to: CGPoint(x: 0, y: 12))
                }
                .stroke(ink.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [2, 1.5]))
                .frame(width: 1, height: 12).padding(.leading, 9)
            }
            .background((selected ? ink : color).opacity(selected ? 0.28 : 0.15), in: Ticket())
            .inactiveDim()
            .help(Text(verbatim: name), tips: tips)
    }
}

/// Jira's coloured priority SVG, given a light disc when sitting on a selection colour.
struct PriorityIcon: View {
    let priority: Priority
    var size: CGFloat = 14
    var tips = true
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        RemoteImage(url: priority.iconUrl, placeholder: "minus")
            .accessibilityLabel(priority.name)
            .frame(width: size, height: size)
            .padding(2)  // constant so the glyph does not shift when the disc appears
            .background(prominence == .increased ? Color.selectionText.opacity(0.9) : .clear, in: .circle)
            .help(Text(priority.name), tips: tips)
    }
}

struct GlassCard<Content: View>: View {
    var title: LocalizedStringKey?
    /// "• 1 task", "• 1d 7h logged", after the hint in the control's style: a figure that belongs to the title.
    var detail: String?
    /// A control after the detail, in the hint's size, shown only while the card is open: "• newest first ↓".
    var accessory: AnyView?
    /// "• M to add", faint, right after the title: the key that acts on the card.
    var hint: String?
    /// Set for a card that folds away: a chevron at the title's trailing end, and a click on the title, fold it.
    var collapsed: Binding<Bool>?
    /// "No work logged": a card with nothing in it is its title alone, with this where a chevron would be.
    var empty: LocalizedStringKey?
    @ViewBuilder var content: Content

    var body: some View {
        Foldable(collapsed: collapsed, gap: title == nil || empty != nil ? 0 : 12) { fold in
            if let title {
                // Keep the title, count and fold together. Move the hint and sort control to a second
                // line if the whole row would truncate a shortcut or crowd out the chevron.
                ViewThatFits(in: .horizontal) {
                    heading(title, inline: true, fold: fold)
                    VStack(alignment: .leading, spacing: 2) {
                        heading(title, inline: false, fold: fold)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            if let hint { Text(standaloneHint(hint)).keyHint(.subheadline) }
                            order
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        } content: {
            // Its own glass container: glass (the composer's Comment button) is drawn by the nearest one, and the
            // page's ignored the fold's clip and opacity, so the button hung below the card while it folded.
            // Several views in `content` sit 12 apart, leading.
            if empty == nil { GlassGroup(spacing: 0) { VStack(alignment: .leading, spacing: 12) { content } } }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frosted(cornerRadius: 20)
    }

    @ViewBuilder private var order: some View {
        if let accessory, collapsed?.wrappedValue != true { accessory.fixedSize() }
    }

    private func heading(_ title: LocalizedStringKey, inline: Bool, fold: @escaping () -> Void) -> some View {
        HStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(title).font(.headline).foregroundStyle(.secondary).fixedSize().accessibilityAddTraits(.isHeader)
                if inline, let hint { Text(hint).keyHint(.subheadline).accessibilityLabel(standaloneHint(hint)) }
                if let detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary) }
                if inline { order }
                if let empty {
                    Spacer(minLength: 8)
                    Text(empty).font(.subheadline).foregroundStyle(.tertiary)
                }
            }
            if let collapsed {
                Spacer(minLength: 8)
                Disclosure(collapsed: collapsed.wrappedValue, fold: fold)
            }
        }
    }
}

/// Under an editor that cannot keep all of what it opened (`ADFNode.hasLossyNodes`): what saving loses, and a
/// link to the web, which keeps it. `onOpen` runs as the link opens: an editor closes, as the web's takes over.
struct LossyNote: View {
    let text: LocalizedStringKey
    let url: URL
    var link: LocalizedStringResource = "Edit on the web…"
    var onOpen: () -> Void = {}

    var body: some View {
        var web = AttributedString(localized: link)
        web.link = url
        return Label {
            Text(text) + Text(verbatim: " ") + Text(web)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .font(.caption).foregroundStyle(.orange)
        // Every line, in a form that would rather cut it to one (New Issue): the window grows instead.
        .fixedSize(horizontal: false, vertical: true)
        .environment(
            \.openURL,
            OpenURLAction { url in
                onOpen()
                return .systemAction(url)
            })
    }
}

/// A header over content that a click on the header folds away and back: a card, a person's work log.
struct Foldable<Header: View, Content: View>: View {
    /// Nil for content that does not fold.
    var collapsed: Binding<Bool>?
    /// The gap under the header. It folds with the content, so nothing changes size once the fold is over.
    var gap: CGFloat
    @ViewBuilder var header: (@escaping () -> Void) -> Header
    @ViewBuilder var content: Content
    /// The content's height while it folds or unfolds: from what is on screen to nothing, or back. Nil at rest.
    @State private var clip: CGFloat?
    /// Read only when the content folds, so kept where SwiftUI does not watch: as state, the window's edge changed on
    /// every frame of a scroll and re-rendered every card, a 250-comment thread included, each time.
    @State private var measured = FoldMeasure()
    /// Without bounce: a spring's overshoot is a share of the distance, and a long fold travels far.
    private static var curve: Animation { .smooth(duration: 0.25) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header(fold)
                .contentShape(.rect)
                .onTapGesture { fold() }
                .background(ScrollProbe(measured: measured))
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    measured.header = $0
                }
            if collapsed?.wrappedValue != true || clip != nil {
                content
                    .padding(.top, gap)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        measured.content = $0
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: clip, alignment: .top)
                    // Clipped only while folding: at rest a focus ring may reach past the edge.
                    .clipShape(.rect.inset(by: clip == nil ? -1000 : 0))
                    .opacity(collapsed?.wrappedValue == true ? 0 : 1)  // and fades, as it did before
            }
        }
    }

    /// Folds or unfolds over what is on screen only. Animated over its whole height, a long thread (thousands of
    /// points) spent the animation below the window's edge and showed only its last few frames, as a jump.
    private func fold() {
        guard let collapsed else { return }
        // How much of the content the window shows: the rest changes unseen.
        let m = measured
        let onScreen = { max(0, min(m.content, m.visibleBottom - m.header)) }
        var still = Transaction()
        still.disablesAnimations = true
        if Motion.reduced {
            withTransaction(still) { collapsed.wrappedValue.toggle() }
        } else if collapsed.wrappedValue {
            withTransaction(still) { clip = 0 }
            collapsed.wrappedValue = false
            // A turn later the content is laid out, so its height is known.
            Task { @MainActor in
                withAnimation(Self.curve) {
                    clip = onScreen()
                } completion: {
                    withTransaction(still) { clip = nil }
                }
            }
        } else {
            withTransaction(still) { clip = onScreen() }
            Task { @MainActor in
                collapsed.wrappedValue = true
                withAnimation(Self.curve) {
                    clip = 0
                } completion: {
                    withTransaction(still) { clip = nil }
                }
            }
        }
    }
}

/// What a fold needs to know about its header: its height, its content's, and where the window's bottom edge is.
@MainActor private final class FoldMeasure {
    var content: CGFloat = 0
    var header: CGFloat = 0
    /// The header's AppKit view, placed under it by `ScrollProbe`.
    weak var probe: NSView?
    /// The scroll view's bottom edge from the header's top, read when a fold starts. Watched through SwiftUI's
    /// geometry instead, it changed on every frame of a scroll and cost the page a layout pass each time.
    var visibleBottom: CGFloat {
        guard let probe, let sv = probe.enclosingScrollView, let doc = sv.documentView else { return .infinity }
        return probe.convert(sv.documentVisibleRect, from: doc).maxY
    }
}

/// An empty view under a header, so the fold can ask AppKit where the header sits in its scroll view.
private struct ScrollProbe: NSViewRepresentable {
    let measured: FoldMeasure
    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView()
        measured.probe = v
        return v
    }
    func updateNSView(_ v: ProbeView, context: Context) { measured.probe = v }

    final class ProbeView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// White on white (black on black in dark mode): the window background at partial opacity with a hairline,
    /// like a Tahoe sidebar. Materials carry a grey tint, and lensing glass is too busy for text.
    func frosted(cornerRadius r: CGFloat, opacity: Double = 0.7) -> some View {
        background(.background.opacity(opacity), in: .rect(cornerRadius: r))
            // The stroke's hit area can include the exact middle row of a folded card, across its whole header.
            .overlay(
                RoundedRectangle(cornerRadius: r).strokeBorder(.quaternary.opacity(0.6), lineWidth: 1).allowsHitTesting(
                    false))
    }
}

/// "1 issue", "2 issues", "50+ issues" for subtitles; the plural forms live in the string catalog.
func issues(_ n: Int, more: Bool = false) -> String {
    more ? String(localized: "\(n)+ issues") : String(localized: "\(n) issues")
}

/// A text field that VoiceOver names: outside a form, macOS shows a field's title as its placeholder only, which
/// goes with the first character typed.
@MainActor func namedField(_ title: LocalizedStringKey, text: Binding<String>, axis: Axis = .horizontal) -> some View {
    TextField(title, text: text, axis: axis).accessibilityLabel(title)
}

/// A small-caps caption over a value: the issue page's fields and the New Issue window's.
@MainActor func field<V: View>(_ name: LocalizedStringKey, hint: String? = nil, @ViewBuilder _ value: () -> V)
    -> some View
{
    field(Text(name), hint: hint, value)
}

/// The same under a name that is not the app's to translate.
@MainActor func field<V: View>(_ name: Text, hint: String? = nil, @ViewBuilder _ value: () -> V) -> some View {
    let caption = name.textCase(.uppercase).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        .accessibilityHidden(true)  // each value says its field's name instead: one stop, not two
    return VStack(alignment: .leading, spacing: 4) {
        // "ASSIGNEE • A to assign to…" on one line where it fits; in a narrow column the hint takes a line of its own
        // rather than breaking mid-phrase.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                caption
                if let hint { Text(hint).keyHint(.caption2).accessibilityLabel(standaloneHint(hint)) }
            }
            VStack(alignment: .leading, spacing: 2) {
                caption
                if let hint {
                    Text(standaloneHint(hint)).keyHint(.caption2)
                }
            }
        }
        value().accessibilityLabel { value in
            name
            value
        }
    }
}

/// A hint starting its own line has no preceding caption to separate it from.
private func standaloneHint(_ hint: String) -> String {
    hint.hasPrefix("• ") ? String(hint.dropFirst(2)) : hint
}

extension Text {
    /// A key hint ("• M to add"): a shade fainter than the caption it follows.
    func keyHint(_ font: Font) -> some View { self.font(font).foregroundStyle(.secondary.opacity(0.9)) }
}

extension View {
    func errorAlert(_ error: Binding<String?>, title: String? = nil) -> some View {
        alert(
            title ?? String(localized: "Something went wrong"),
            isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })
        ) {
            Button("OK") { error.wrappedValue = nil }
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }

    /// Puts the keyboard in `focus` as the view appears. Focus set in the same pass that creates the field is
    /// lost; one turn of the run loop later it sticks.
    func focusSoon(
        _ focus: FocusState<Bool>.Binding, if wanted: @autoclosure @escaping @MainActor () -> Bool = true
    ) -> some View {
        task { if wanted() { DispatchQueue.main.async { focus.wrappedValue = true } } }
    }
}

/// During a window fade, an Accessibility request for the app's windows can block the main thread
/// for half a second as the next window takes the keyboard (CON-280, CON-473).
struct NoCloseFade: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() { window?.animationBehavior = .none }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

/// Sees events of `mask` aimed at the window this view sits in, before any view handles them; return nil to swallow one.
/// Invisible to clicks. SwiftUI has no modifier for a key press outside a focused view.
struct WindowEventMonitor: NSViewRepresentable {
    let mask: NSEvent.EventTypeMask
    let handler: (NSEvent) -> NSEvent?

    func makeNSView(context: Context) -> MonitorView { MonitorView(mask: mask) }
    func updateNSView(_ view: MonitorView, context: Context) { view.handler = handler }

    final class MonitorView: NSView {
        let mask: NSEvent.EventTypeMask
        var handler: (NSEvent) -> NSEvent? = { $0 }
        nonisolated(unsafe) private var monitor: Any?

        init(mask: NSEvent.EventTypeMask) {
            self.mask = mask
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
                guard let self, e.window === self.window else { return e }
                return self.handler(e)
            }
        }
    }
}

/// The preview column's least size, kept from its last measurement. The split view asks for it with every change of
/// the page, two or three times a pass, and SwiftUI then measures the whole page at no width: 8 to 13 ms of each step
/// between issues. It is the comment box's toolbar's width on every issue; what does move it (a reply box opening)
/// is measured once the page has been still for a moment.
struct SettledMinimum<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var kept = KeptMinimum()

    var body: some View { KeepingMinimum(kept: kept, turn: kept.turn) { content } }
}

@MainActor @Observable final class KeptMinimum {
    /// A new value has the column laid out again, and so measured.
    private(set) var turn = 0
    @ObservationIgnored private var size: CGSize?
    @ObservationIgnored private var measured: TimeInterval = 0
    @ObservationIgnored private var due: DispatchWorkItem?

    func least(_ measure: () -> CGSize) -> CGSize {
        let now = ProcessInfo.processInfo.systemUptime
        guard let size else {
            let fresh = measure()
            (size, measured) = (fresh, now)
            return fresh
        }
        // Not for the questions that follow a measurement, its own pass's: each would ask for the next one, forever.
        if now - measured > 0.1 {
            due?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.size = nil
                self?.turn += 1
            }
            due = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
        return size
    }
}

private struct KeepingMinimum: Layout {
    let kept: KeptMinimum
    let turn: Int

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard proposal == .zero, Thread.isMainThread else { return subviews[0].sizeThatFits(proposal) }
        return MainActor.assumeIsolated { kept.least { subviews[0].sizeThatFits(proposal) } }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }

    // None: a column has nothing to align with, and the page's own guides are found by measuring it at no width too.
    func explicitAlignment(
        of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? { nil }
    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? { nil }
}

/// Lays the window's toolbar out before a frame is committed whenever a SwiftUI toolbar item has changed width (the
/// list's count arriving, a longer title). AppKit's own pass cannot: an item that grows during the toolbar's layout
/// re-requests one that is dropped when the pass returns, and a change SwiftUI applies inside the commit comes after
/// every pass. Either way the frame would show the new content centred in the old item viewer, the list title over
/// the sidebar toggle, until the next pass.
struct ToolbarRelayout: NSViewRepresentable {
    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        nonisolated(unsafe) private var observer: CFRunLoopObserver?
        private var widths: [ObjectIdentifier: CGFloat] = [:]
        /// Found once per window: the search walked the whole window tree on every run-loop pass, which kept a
        /// core a third busy while any other window turned the loop.
        private weak var cachedToolbar: NSView?
        /// Whether a class is one of SwiftUI's hosting views, by its name, asked once a class: made and searched for
        /// every item on every run-loop pass, the name was two thirds of what a pass cost.
        private static var hosting: [ObjectIdentifier: Bool] = [:]

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
            cachedToolbar = nil
            guard window != nil else { return }
            // CoreAnimation commits at order 2_000_000; this runs just before, after AppKit's and SwiftUI's passes.
            observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_999
            ) {
                [weak self] _, _ in
                MainActor.assumeIsolated { self?.relayoutIfChanged() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        deinit { if let observer { CFRunLoopObserverInvalidate(observer) } }

        /// A window's first content is laid out and flushed inside the call that orders it on screen, with no
        /// run-loop turn in between; this is the one hook after that layout and before the flush.
        override func viewWillDraw() {
            super.viewWillDraw()
            relayoutIfChanged()
        }

        private func relayoutIfChanged() {
            guard let window, window.isVisible, window.occlusionState.contains(.visible), let toolbar = toolbarView,
                let items = window.toolbar?.items
            else { return }
            var changed = toolbar.needsLayout
            for v in items.compactMap(\.view) {
                let kind = ObjectIdentifier(type(of: v))
                if Self.hosting[kind] == nil {
                    Self.hosting[kind] = String(describing: type(of: v)).contains("Hosting")
                }
                guard Self.hosting[kind] == true else { continue }
                // Measured only once SwiftUI has marked the item dirty, or the first time: a fitting size costs a
                // constraint pass, and other windows turn the run loop all the time (a board, an animation).
                let key = ObjectIdentifier(v)
                guard widths[key] == nil || v.needsLayout || v.needsUpdateConstraints else { continue }
                let width = v.fittingSize.width  // asking applies a pending SwiftUI change now, before the commit
                if widths.updateValue(width, forKey: key) != width { changed = true }
            }
            guard changed else { return }
            toolbar.needsLayout = true
            toolbar.layoutSubtreeIfNeeded()
        }

        /// The toolbar view lays its items out on its own layout pass; nothing public asks for one. It sits two
        /// levels under the titlebar container, so the search walks the titlebar's siblings of the content view.
        private var toolbarView: NSView? {
            if let cachedToolbar, cachedToolbar.window === window { return cachedToolbar }
            func find(_ v: NSView) -> NSView? {
                if String(describing: type(of: v)) == "NSToolbarView" { return v }
                for s in v.subviews where s !== window?.contentView { if let t = find(s) { return t } }
                return nil
            }
            cachedToolbar = window?.contentView?.superview.flatMap(find)
            return cachedToolbar
        }
    }
}

/// The issue list under a view, or without one the first table (a SwiftUI List), depth first. On macOS 15 the
/// sidebar's list comes before the issue list in the window, and the arrows went to it (CON-357).
@MainActor func firstTable(in v: NSView) -> NSTableView? {
    var first: NSTableView?
    func issueList(_ v: NSView) -> NSTableView? {
        if let t = v as? NSTableView {
            if t is IssueOutline { return t }
            if first == nil { first = t }
            return nil
        }
        for s in v.subviews { if let t = issueList(s) { return t } }
        return nil
    }
    return issueList(v) ?? first
}

/// The toolbar search field's prompt ends in "…" when it is wider than the field (German, or the main window at its
/// 1100 pt minimum) instead of being cut mid-word (CON-270). The cell draws the prompt with its own line break mode,
/// which AppKit's search field leaves at clipping. Set on the window's search items as they are, and as the toolbar
/// adds one; each update by SwiftUI resets it, to what `.truncationMode` outside `.searchable` says (CON-505).
struct SearchFieldTruncation: NSViewRepresentable {
    static let compactID = "compactSearch"
    var compactWidth: CGFloat?
    var focused: Bool
    var query: String
    var onExpansion: (Bool) -> Void
    func makeNSView(context: Context) -> Applier { Applier() }
    func updateNSView(_ view: Applier, context: Context) {
        view.onExpansion = onExpansion
        view.compactWidth = compactWidth
        view.focused = focused
        view.query = query
        view.apply()
    }

    final class Applier: NSView {
        var compactWidth: CGFloat?
        var focused = false
        var query = ""
        var onExpansion: ((Bool) -> Void)?
        private var expanded = false
        // AppKit pins a nonempty field open. Leave the filter in SwiftUI and
        // clear only the editor while it folds, without sending a search action.
        @objc private func editingEnded(_ n: Notification) {
            guard compactWidth != nil, let field = n.object as? NSSearchField,
                field === collapsed?.firstItem, !field.stringValue.isEmpty
            else { return }
            field.stringValue = ""
        }

        private func restoreQuery(in field: NSSearchField) {
            if field.stringValue.isEmpty && !query.isEmpty { field.stringValue = query }
        }

        // AppKit sets focus at the end of the opening animation. Move the
        // actions aside on its first frame and restore them on the last.
        @objc private func widthChanged(_ n: Notification) {
            guard let field = n.object as? NSSearchField, field === collapsed?.firstItem, compactWidth != nil else {
                return
            }
            let active = field.frame.width > AppZoom.controlSize + 1
            if expanded != active {
                expanded = active
                if active { restoreQuery(in: field) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.compactWidth != nil, self.expanded == active else { return }
                    self.onExpansion?(active)
                }
            }
        }
        @objc private func lostKeyWindow() {
            guard compactWidth != nil, let item = searchItem, item.searchField.currentEditor() != nil else { return }
            item.endSearchInteraction()
        }

        private var collapsed: NSLayoutConstraint?
        private var limit: NSLayoutConstraint?
        private var preferred: CGFloat?
        nonisolated(unsafe) private var observer: (any NSObjectProtocol)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(lostKeyWindow), name: NSWindow.didResignKeyNotification, object: window)
            apply()
            // SwiftUI fills the toolbar in after the content joins the window; the item is added a turn later.
            observer = NotificationCenter.default.addObserver(
                forName: NSToolbar.willAddItemNotification, object: nil, queue: .main
            ) { [weak self] n in
                guard n.userInfo?["item"] is NSSearchToolbarItem, let self else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.apply() } }
            }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

        private var fields: [NSSearchField] {
            (window?.toolbar?.items ?? []).compactMap { ($0 as? NSSearchToolbarItem)?.searchField }
        }

        private var searchItem: NSSearchToolbarItem? {
            window?.toolbar?.items.lazy.compactMap { $0 as? NSSearchToolbarItem }.first
        }

        func apply() {
            guard let item = searchItem else { return }
            let field = item.searchField
            SearchFieldTruncation.truncateTail(field)
            if let compactWidth {
                if collapsed?.firstItem !== field {
                    collapsed?.isActive = false
                    limit?.isActive = false
                    preferred = item.preferredWidthForSearchField
                    if field.currentEditor() == nil && !focused && !query.isEmpty {
                        field.stringValue = ""
                    }
                    // A soft constraint asks for the native magnifier. AppKit can override
                    // it for clicks, keyboard focus and accessibility actions.
                    let constraint = field.widthAnchor.constraint(lessThanOrEqualToConstant: AppZoom.controlSize)
                    let center = NotificationCenter.default
                    center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
                    center.removeObserver(self, name: NSControl.textDidEndEditingNotification, object: nil)
                    center.addObserver(
                        self, selector: #selector(widthChanged), name: NSView.frameDidChangeNotification, object: field)
                    center.addObserver(
                        self, selector: #selector(editingEnded), name: NSControl.textDidEndEditingNotification,
                        object: field)
                    constraint.identifier = SearchFieldTruncation.compactID
                    constraint.priority = .defaultLow
                    constraint.isActive = true
                    collapsed = constraint
                    // preferredWidth is read on focus. A resize while editing
                    // also needs to shrink the live field clear of Refresh.
                    let maximum = field.widthAnchor.constraint(lessThanOrEqualToConstant: compactWidth)
                    maximum.priority = .init(rawValue: 999)
                    maximum.isActive = true
                    limit = maximum
                }
                // A query entered before the preview opened pins the native
                // minimum at 240 pt. Release the cap as soon as focus returns.
                let maximum =
                    !focused && !query.isEmpty && field.currentEditor() == nil
                    ? AppZoom.controlSize : compactWidth
                if limit?.constant != maximum { limit?.constant = maximum }
                if item.preferredWidthForSearchField != compactWidth {
                    item.preferredWidthForSearchField = compactWidth
                }
            } else if let collapsed {
                collapsed.isActive = false
                limit?.isActive = false
                limit = nil
                if let preferred { item.preferredWidthForSearchField = preferred }
                self.collapsed = nil
                expanded = false
                restoreQuery(in: field)
            }
        }

        /// Text the app itself puts in the field (a saved list's, a link's key) keeps, on Sequoia, the colour SwiftUI
        /// resolved for it then: black on dark after a change of appearance (CON-359). Put in anew, it follows.
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            guard #unavailable(macOS 26) else { return }
            for field in fields {
                if let editor = field.currentEditor() {
                    editor.textColor = field.textColor
                } else {
                    field.stringValue = field.stringValue
                }
            }
        }
    }

    /// Once per field: a field already set is left alone.
    @MainActor static func truncateTail(_ field: NSSearchField) {
        guard let cell = field.cell, cell.lineBreakMode != .byTruncatingTail else { return }
        cell.lineBreakMode = .byTruncatingTail
        cell.truncatesLastVisibleLine = true
    }
}

extension NSApplication {
    /// The second click of a double-click on a button that opens a new window: the first one has opened it (CON-515).
    var isSecondClick: Bool { currentEvent.map { $0.type == .leftMouseUp && $0.clickCount > 1 } ?? false }
}

extension NSWindow {
    /// Escape clears the search field explicitly on Tahoe. A comment box gives
    /// the keyboard back to the list without discarding its draft.
    func escapeEditor(clearSearch: () -> Void) -> Bool {
        guard let editor = firstResponder as? NSTextView else { return false }
        if editor.isFieldEditor {
            guard editor.delegate is NSSearchField else { return false }
            clearSearch()
        }
        focusList()
        return true
    }

    /// Puts the keyboard on the issue list (the window's table), or on nothing when there is none.
    func focusList() { makeFirstResponder(contentView.flatMap(firstTable)) }

    /// A popover hangs from this window. Its Escape arrives tagged with this window on Tahoe and must close it.
    /// Known by its class: macOS 27 hangs a window-sharing button at the traffic lights as a child window of
    /// every window, so "any visible child" was always true.
    var showsPopover: Bool {
        childWindows?.contains { $0.isVisible && NSStringFromClass(type(of: $0)).contains("Popover") } == true
    }
}

/// A closed popover leaves the keyboard on the window's first key view when it had a text field of its own: the
/// search field in the list window, the comment box in an issue window. The list, or nothing, is where it came from.
@MainActor enum PopoverFocusReturn {
    static func install() {
        NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: nil, queue: .main) {
            _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let w = NSApp.keyWindow, w.firstResponder is NSTextView else { return }
                    w.focusList()
                }
            }
        }
    }
}

extension View {
    /// Marks a value the user can change: it lights up under the pointer, as a field does on the web. Read-only
    /// values stay plain, so the two can be told apart. Off, it changes nothing.
    func editable(_ on: Bool = true) -> some View { modifier(Editable(on: on)) }
}

private struct Editable: ViewModifier {
    let on: Bool
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(hover && on ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 6))
            .padding(.horizontal, -6).padding(.vertical, -3)  // the highlight draws outside; nothing moves
            .onHover { hover = $0 }
    }
}

/// Sequoia draws a toolbar button for its window as it is when the button's state or the look changes, and not again as
/// the window comes forward: enabled in a window still out of sight, or recoloured behind another app, it stayed pale
/// (CON-359). Only a new state draws it, so each window that comes forward has its buttons put off and on.
@MainActor enum ToolbarRepaint {
    static func install() {
        guard #unavailable(macOS 26) else { return }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main
        ) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                @MainActor func buttons(in v: NSView) -> [NSButton] {
                    (v as? NSButton).map { [$0] } ?? v.subviews.flatMap(buttons)
                }
                for b in (window?.toolbar?.items ?? []).compactMap(\.view).flatMap(buttons)
                where b.isEnabled && window?.firstResponder !== b {  // put off, it would lose the keyboard
                    b.isEnabled = false
                    b.isEnabled = true
                }
            }
        }
    }
}

/// AppKit swallows the click that dismisses a menu. Here it goes on to whatever it landed on, so a right-click
/// on a project followed by a click on the disclosure beside it needs no third click.
@MainActor enum MenuClickThrough {
    static func install() {
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) {
            note in
            // Chip menus hop to the chip under the mouse on their own (ChipMenuController).
            let chip = (note.object as? NSMenu)?.identifier?.rawValue == "chip"
            MainActor.assumeIsolated {
                // Tracking ends on the mouse-up of the click that closed the menu. A click on an item ends
                // over the menu's own window; one outside ends over whatever is under the mouse.
                guard !chip, let e = NSApp.currentEvent, e.type == .leftMouseUp || e.type == .rightMouseUp
                else { return }
                let at = NSEvent.mouseLocation
                let top = NSWindow.windowNumber(at: at, belowWindowWithWindowNumber: 0)
                guard let window = NSApp.window(withWindowNumber: top), !window.className.contains("Menu")
                else { return }
                let down: NSEvent.EventType = e.type == .leftMouseUp ? .leftMouseDown : .rightMouseDown
                let local = window.convertPoint(fromScreen: at)
                DispatchQueue.main.async {
                    for type in [down, e.type] {
                        guard
                            let replay = NSEvent.mouseEvent(
                                with: type, location: local, modifierFlags: e.modifierFlags,
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: top, context: nil,
                                eventNumber: 0, clickCount: 1, pressure: 1)
                        else { continue }
                        window.sendEvent(replay)
                    }
                }
            }
        }
    }
}

extension Binding where Value: Sendable {
    /// `Binding($optional)` force-unwraps on every read, and SwiftUI reads a child's bindings once more after
    /// the value went nil (Save sets the draft to nil while the editor is still on screen), which crashed.
    /// This one hands back `fallback` instead.
    init(_ source: Binding<Value?>, or fallback: Value) {
        // Writes after the draft went nil are the field's own echo of its last text; taking them would reopen it.
        self.init(
            get: { source.wrappedValue ?? fallback },
            set: { if source.wrappedValue != nil { source.wrappedValue = $0 } })
    }
}

/// The window toolbar's background, drawn: a blur washed nearly white (black in dark mode) over the toolbar's
/// height, ending at the system's hairline. Shown only while content is under it, as the window's own is.
struct ToolbarBand: View {
    let visible: Bool

    var body: some View {
        GeometryReader { g in
            band.frame(height: g.safeAreaInsets.top).offset(y: -g.safeAreaInsets.top)
        }
        .opacity(visible ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: visible)
        .allowsHitTesting(false)
    }

    /// A light blur, dimmed by half, ending at the hairline: what the window draws under its own toolbar, where
    /// the content stays visible through it.
    private var band: some View {
        BackdropBlur(radius: 5)
            .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.5))
            .overlay(alignment: .bottom) { Divider() }
    }

}

/// A plain blur of whatever is behind it, without a material's tint: Core Animation's backdrop layer, which is what
/// the window draws under its own toolbar. Not public API; where the class is missing, the bar material stands in.
struct BackdropBlur: NSViewRepresentable {
    var radius: CGFloat

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        guard let backdrop = NSClassFromString("CABackdropLayer") as? CALayer.Type,
            let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
            let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "gaussianBlur")?
                .takeUnretainedValue() as? NSObject
        else {
            let e = NSVisualEffectView()
            e.material = .titlebar
            e.blendingMode = .withinWindow
            return e
        }
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        let layer = backdrop.init()
        layer.filters = [filter]
        layer.setValue(0.5, forKey: "scale")  // blurred anyway: half resolution is half the work
        v.layer = layer
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {}
}

/// The fold chevron at the end of a card's title or a group's row: down while open, sideways while folded.
struct Disclosure: View {
    let collapsed: Bool
    let fold: () -> Void
    var body: some View {
        // A button, for the keyboard: a tapped image takes no focus from Full Keyboard Access (CON-550).
        Button(action: fold) {
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(collapsed ? -90 : 0))
                .frame(width: 18, height: 18)
                .contentShape(.focusEffect, .rect(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .onKeyPress(keys: [.return, "\u{3}"]) { _ in  // U+0003: the keypad's Enter
            fold()
            return .handled
        }
        .accessibilityLabel(collapsed ? Text("Expand") : Text("Collapse"))
    }
}

/// Cards and work-log groups folded on this Mac, by account and issue ("QA-14|comments").
enum Folds {
    static func key(_ account: UUID) -> String { "foldedSections.\(account)" }
    static func load(_ account: UUID, defaults: UserDefaults = .conductor) -> Set<String> {
        Set(defaults.stringArray(forKey: key(account)) ?? [])
    }
    static func save(_ folded: Set<String>, for account: UUID, defaults: UserDefaults = .conductor) {
        defaults.set(Array(folded.prefix(1000)), forKey: key(account))
    }
}

/// Nonstandard subtask and child orders, by issue key. Windows for the same account share one @AppStorage value.
enum ChildSorts {
    static func key(_ account: UUID) -> String { "childSorts.\(account)" }
    static let standard = ListFilters.Sort(field: .status, descending: false)
    static func decode(_ data: Data) -> [String: ListFilters.Sort] {
        (try? JSONDecoder().decode([String: ListFilters.Sort].self, from: data)) ?? [:]
    }
}

/// Arrow keys, Page Up and Down (fn-↑↓), Home and End (fn-←→), ⌥/⌘ with the arrows and Space scroll an issue page as
/// they scroll a web page, once the page has the keyboard: in the preview column after a click on the page or → from
/// the list (← goes back to the list), in an issue window whenever no editor has it. Sits behind the page's content.
struct PageKeys: NSViewRepresentable {
    let standalone: Bool
    var reveal: PageReveal?
    /// The issue on the page, for its place (see `Returning`).
    var shown: IssueTarget?
    /// The page pulled down past its top (see `PullToRefresh`).
    var refresh: () -> Void = {}
    func makeNSView(context: Context) -> PageKeyView { PageKeyView() }
    func updateNSView(_ v: PageKeyView, context: Context) {
        v.standalone = standalone
        v.shown = shown
        v.refresh = refresh
        reveal?.page = v
    }
}

/// A list the main window comes back to (see `RootView.left`) is as it was left, as a tab come back to: its issue in
/// the preview, the list on its place (`ScrollMemory`) and the issue's page on its own. Set as the window goes back,
/// until the list's rows and the issue's page have opened.
@MainActor enum Returning {
    /// The next list to open is one come back to with its selection: the selected row stays where the place has it,
    /// in the window or out of it (see `IssueTable.Coordinator.open`).
    static var list = false
    /// The selection about to change is the list's own, put back, not a row picked: the keyboard stays where it is
    /// (the sidebar, walked with the arrows), where a pick hands it to the list.
    static var selection = false
    /// The issue whose page opens where it was left, not at its top.
    static var page: IssueTarget?
    /// How far down each issue's page stood in the preview when it was last left.
    static var places: [IssueTarget: CGFloat] = [:]

    /// Where the page now showing `target` opens: its place when the window came back to it, else the top (nil).
    static func take(_ target: IssueTarget?) -> CGFloat? {
        defer { page = nil }
        return target.flatMap { $0 == page ? places[$0] : nil }
    }
}

/// Pull to refresh, as on iOS: a scroll view at its top pulled down past it by `threshold` runs `action`, once a
/// pull. A spinner fades in over the gap as it opens and turns once the pull has fired. A scroll thrown at the top
/// from further down bounces as far and does not count: the pull starts at the top. (Not by the event's phases: a
/// table scrolls outside the app's event loop, where `NSApp.currentEvent` is whatever came before.)
@MainActor final class PullToRefresh {
    nonisolated static let threshold: CGFloat = 64
    private weak var sv: NSScrollView?
    private let action: @MainActor () -> Void
    private let spinner = NSProgressIndicator()
    private var fired = false
    /// The scroll under way began with the view at its top.
    private var fromTop = false
    /// A scroll is under way.
    private var live = false
    nonisolated(unsafe) private var observers: [Any] = []

    init(_ sv: NSScrollView, action: @escaping @MainActor () -> Void) {
        (self.sv, self.action) = (sv, action)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = true
        spinner.isHidden = true
        spinner.setAccessibilityElement(false)  // the pull is a pointer's; VoiceOver has Refresh, and its result spoken
        sv.addSubview(spinner)
        sv.contentView.postsBoundsChangedNotifications = true
        let watch = {
            [weak self] (name: Notification.Name, object: Any, then: @escaping @MainActor (PullToRefresh) -> Void) in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self { then(self) } }
            }
        }
        observers = [
            watch(NSView.boundsDidChangeNotification, sv.contentView) { $0.scrolled() },
            watch(NSScrollView.willStartLiveScrollNotification, sv) { ($0.live, $0.fromTop) = (true, $0.pull >= -1) },
            watch(NSScrollView.didEndLiveScrollNotification, sv) { ($0.live, $0.fromTop) = (false, false) },
        ]
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The scroll view goes on without this: its spinner goes with it.
    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        spinner.removeFromSuperview()
    }

    /// Whether a pull of `pull` points fires: far enough, not fired already, and begun at the top (`fromTop`).
    nonisolated static func fires(pull: CGFloat, fired: Bool, fromTop: Bool) -> Bool {
        !fired && fromTop && pull >= threshold
    }

    /// Whether the spinner shows at a pull of `pull`: with room for it in the gap, and coming up only inside a
    /// scroll. A window resized through Accessibility (a window manager) reads for one pass as pulled down by its
    /// toolbar's height, and the spinner that pass brought up stayed in the toolbar.
    nonisolated static func shows(pull: CGFloat, side: CGFloat, live: Bool, shown: Bool) -> Bool {
        pull >= side + 8 && (live || shown)
    }

    /// How far the view is pulled down past its top; negative once scrolled down.
    private var pull: CGFloat { sv.map { -$0.contentInsets.top - $0.contentView.bounds.minY } ?? 0 }

    private func scrolled() {
        guard let sv else { return }
        let (top, pull) = (sv.contentInsets.top, pull)
        guard pull > 0 else {
            if !spinner.isHidden {
                spinner.isHidden = true
                spinner.stopAnimation(nil)
            }
            fired = false
            return
        }
        // In the middle of the gap between the toolbar and the page's top.
        let side = spinner.fittingSize.height
        let y = top + (pull - side) / 2
        spinner.frame = NSRect(
            // The list's table runs under the sidebar: the middle of what shows.
            x: sv.safeAreaRect.midX - side / 2, y: sv.isFlipped ? y : sv.bounds.height - y - side, width: side,
            height: side)
        spinner.isHidden = !Self.shows(pull: pull, side: side, live: live, shown: !spinner.isHidden)
        spinner.alphaValue = fired ? 1 : min(1, pull / Self.threshold)
        guard Self.fires(pull: pull, fired: fired, fromTop: fromTop) else { return }
        fired = true
        spinner.startAnimation(nil)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        // A turn later: this is inside the scroll.
        DispatchQueue.main.async(execute: action)
    }
}

/// Brings what a key acts on into view, with room around it, before the key's action runs: on a long page the target
/// was often off screen, and a popover or editor opening there looked as if the key did nothing. Layout records where
/// each target is (`pageTarget`); a class, so neither that nor scrolling redraws the page.
@MainActor final class PageReveal {
    /// The page's coordinate space, set on the page that `PageKeys` sits behind.
    nonisolated static let space = "page"
    /// The margin a target keeps from the toolbar and the window's bottom.
    nonisolated static let room: CGFloat = 48
    fileprivate var frames: [AnyHashable: CGRect] = [:]
    /// Where each target was laid out last, kept when it leaves the screen: far down a long page (a thread of 250
    /// comments) the comment box had no frame, M focused it where it was and the page stood still (CON-300).
    fileprivate var lastFrames: [AnyHashable: CGRect] = [:]
    private var request = 0
    fileprivate weak var page: PageKeyView? {
        didSet {
            guard let page, let y = opening else { return }
            opening = nil
            page.open(at: y)
        }
    }
    /// A place to open on (see `open`), asked for before the page's view was there.
    private var opening: CGFloat?

    enum Placement {
        /// A row a popover hangs from: centred, which leaves the popover room either way.
        case middle
        /// An editor that opens at the target's top: the page's top when that shows it, else the target's top a margin
        /// under the toolbar. Only its first 320 points need to show.
        case start
    }

    /// Where the page's clip view goes to show `r` (document coordinates, y down), or nil when `r` is in view with room
    /// around it already. `visible` is the clip's bounds; `top` and `bottom` are its insets (the toolbar), so the page's
    /// top is at -top; `page` is the document's height.
    nonisolated static func destination(
        showing r: CGRect, _ placement: Placement, visible: CGRect, top inset: CGFloat, bottom: CGFloat, page: CGFloat
    ) -> CGFloat? {
        var r = r
        if placement == .start { r.size.height = min(r.height, 320) }
        let top = visible.minY + inset
        let height = visible.height - inset - bottom
        if r.minY >= top + room, r.maxY <= top + height - room { return nil }
        var y: CGFloat
        switch placement {
        case .middle where r.height < height - 2 * room: y = r.midY - height / 2 - inset
        case .start where r.maxY <= height - room: y = -inset
        default: y = r.minY - room - inset
        }
        y = min(max(y, -inset), max(-inset, page - visible.height))
        return abs(y - visible.minY) < 1 ? nil : y
    }

    /// The first of `targets` that is laid out, else where the first that ever was was last: a target off screen can
    /// have left its frame (a row in a lazy grid, whose grid comes after it in `targets`).
    nonisolated static func frame(
        of targets: [AnyHashable], laidOut: [AnyHashable: CGRect], last: [AnyHashable: CGRect]
    ) -> CGRect? {
        targets.lazy.compactMap { laidOut[$0] }.first ?? targets.lazy.compactMap { last[$0] }.first
    }

    /// Scrolls the first of `targets` that is laid out into view and then runs `action`; runs it at once when that is
    /// in view with room around it already, or none was ever on the page. Where the scroll lands the target is looked
    /// for again (see `PageKeyView.reveal`).
    func reveal(_ targets: [AnyHashable], _ placement: Placement, then action: @escaping @MainActor () -> Void) {
        request += 1
        let id = request
        guard let page, Self.frame(of: targets, laidOut: frames, last: lastFrames) != nil else { return action() }
        page.reveal(
            {
                [weak self] in
                guard let self, request == id else { return nil }
                return Self.frame(of: targets, laidOut: frames, last: lastFrames)
            }, placement,
            then: { [weak self] in
                if self?.request == id { action() }
            })
    }

    /// The page on the issue it now shows: at its top, in the same frame (see `PageKeyView.toTop`), or `y` down it,
    /// where the reader left it (see `Returning`).
    func open(at y: CGFloat?) {
        request += 1
        lastFrames.removeAll()
        if let page { page.open(at: y) } else { opening = y }
    }

    /// Keeps where the page stands, for its issue (see `Returning`).
    func keep() { page?.keep() }
}

extension View {
    /// Records where this sits on the page, for `PageReveal`.
    func pageTarget(_ key: AnyHashable, in reveal: PageReveal) -> some View {
        onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(PageReveal.space))
        } action: {
            reveal.frames[key] = $0
            reveal.lastFrames[key] = $0
        }
        .onDisappear { reveal.frames[key] = nil }
    }
}

extension Notification.Name {
    /// Posted by the preview column's page when the keyboard enters or leaves it; `object` is the window.
    static let previewFocus = Notification.Name("previewFocus")
}

final class PageKeyView: NSView {
    var standalone = false
    var shown: IssueTarget?
    var refresh: () -> Void = {}
    private var pull: PullToRefresh?
    /// Where the page opens (see `open`), how far under its top, and until when: its content is laid out, and grows
    /// as the rest of the issue loads, after it is asked for.
    private var opening: (y: CGFloat, until: CFTimeInterval)?
    nonisolated(unsafe) private var monitors: [Any] = []
    nonisolated(unsafe) private var observers: [Any] = []
    private var responderWatch: NSKeyValueObservation?
    private var hadFocus = false

    override var acceptsFirstResponder: Bool { true }
    /// As the page's SwiftUI coordinates: y grows downwards from the page's top.
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pull?.detach()
        pull = nil
        responderWatch = nil
        guard let window else { return }
        if let sv = enclosingScrollView {
            pull = PullToRefresh(sv) { [weak self] in self?.refresh() }
            // The page's content laid out, or grown: its place, while it is still opening on one.
            sv.documentView?.postsFrameChangedNotifications = true
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: sv.documentView, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                })
            place()
        }
        // A scroll of the reader's own lets the place go: the trackpad's or a wheel's (a key's and a reveal's too).
        monitors.append(
            NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                if let self, e.window === self.window { self.opening = nil }
                return e
            } as Any)
        // A click on the page's background or its text takes the keyboard from the list, as a click into a web page
        // does; a click on a control or into an editor keeps what that gives it.
        monitors.append(
            NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                guard let self, let w = self.window, e.window === w, let sv = self.enclosingScrollView,
                    // Not the toolbar, which the page scrolls under: the search field is there (CON-505).
                    w.contentLayoutRect.contains(e.locationInWindow),
                    sv.bounds.contains(sv.convert(e.locationInWindow, from: nil))
                else { return e }
                DispatchQueue.main.async {
                    if w.firstResponder is NSTableView || w.firstResponder === w
                        || IssueListView.searchFieldEditing(w.firstResponder)
                    {
                        w.makeFirstResponder(self)
                    }
                }
                return e
            } as Any)
        monitors.append(
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, e.window === self.window, self.hasKeyboard, self.handle(e) else { return e }
                return nil
            } as Any)
        // The list greys its selection while the keyboard is in the preview, as Mail's does.
        responderWatch = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] w, _ in
            MainActor.assumeIsolated {
                // In a window of its own the page takes a keyboard nothing holds (a new window, after Escape or a
                // popover): only a responder in the page reaches its ⌘C, which copies the key.
                if w.firstResponder === w {
                    DispatchQueue.main.async {
                        if let self, self.standalone, self.window === w, w.firstResponder === w {
                            w.makeFirstResponder(self)
                        }
                    }
                }
                guard let self, !self.standalone, let sv = self.enclosingScrollView else { return }
                let on = (w.firstResponder as? NSView).map { $0 === self || $0.isDescendant(of: sv) } ?? false
                guard on != self.hadFocus else { return }
                self.hadFocus = on
                NotificationCenter.default.post(name: .previewFocus, object: w, userInfo: ["on": on])
            }
        }
    }

    deinit {
        monitors.forEach(NSEvent.removeMonitor)
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The preview goes (another list with no issue picked): its page's place is kept while the scroll view is there.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { keep() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Keeps how far down the preview's page stands, for its issue (see `Returning`).
    func keep() {
        guard !standalone, let shown, let sv = enclosingScrollView else { return }
        Returning.places[shown] = sv.contentView.bounds.minY + sv.contentInsets.top
    }

    /// The page on the issue it now shows: at its top, or `y` under it. The content is laid out after this, and the
    /// comments can come after that: the page goes there as soon as it is long enough, for two seconds at most.
    func open(at y: CGFloat?) {
        toTop()
        opening = y.flatMap { $0 > 0 ? ($0, CACurrentMediaTime() + 2) : nil }
        place(laidOut: false)
    }

    /// `laidOut`: the content is the issue's own, not the last one's still: long enough, the page has its place.
    private func place(laidOut: Bool = true) {
        guard let (y, until) = opening, let sv = enclosingScrollView, let doc = sv.documentView else { return }
        guard CACurrentMediaTime() < until else {
            opening = nil
            return
        }
        let to = y - sv.contentInsets.top
        sv.glide(to: to, animated: false)
        if laidOut, doc.frame.height - sv.contentView.bounds.height >= to { opening = nil }
    }

    /// The page has the keyboard: this view or the page's selectable text has it, or, in a window of its own,
    /// anything but an editor. An editor, the list and the search field keep their arrows.
    private var hasKeyboard: Bool {
        guard let w = window, w.isKeyWindow, let sv = enclosingScrollView else { return false }
        let fr = w.firstResponder
        if fr === self { return true }
        // A description or comment being read is the page's; one being written keeps its arrows.
        if (fr as? NSTextView)?.isEditable == true || fr is NSTableView { return false }
        if let v = fr as? NSView, v.isDescendant(of: sv) { return true }
        return standalone
    }

    /// The page's top at the toolbar's inset, where it rests, in the update that shows the next issue: no frame of it
    /// at the last one's scroll position, as `ScrollViewProxy.scrollTo` left. Through the animator, at once: set on the
    /// clip, a glide of the arrow keys still running carried the next issue on to where the last one was headed.
    func toTop() {
        guard let sv = enclosingScrollView else { return }
        sv.glide(to: -sv.contentInsets.top, animated: false)
    }

    /// `rect` is in the page's coordinates, read again where each scroll lands: there what came on screen is laid out
    /// and the comment thread has measured the rows it scrolled past (its new height reaches SwiftUI 100 ms after the
    /// scroll stops), so a target far down a long page, at a stale or estimated place, is found where it now is. At
    /// most `tries` scrolls, then `action`. See `PageReveal`.
    func reveal(
        _ rect: @escaping @MainActor () -> CGRect?, _ placement: PageReveal.Placement, tries: Int = 3,
        then action: @escaping @MainActor () -> Void
    ) {
        opening = nil
        guard tries > 0, let r = rect(), let sv = enclosingScrollView, let doc = sv.documentView,
            let y = PageReveal.destination(
                showing: convert(r, to: doc), placement, visible: sv.contentView.bounds, top: sv.contentInsets.top,
                bottom: sv.contentInsets.bottom, page: doc.frame.height)
        else { return action() }
        let clip = sv.contentView
        // From afar, as `glide`: a screen short of where it lands, not every screen of the page on the way.
        let far = y - clip.bounds.minY
        let isFar = abs(far) > 2 * clip.bounds.height
        if isFar {
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y - (far > 0 ? clip.bounds.height : -clip.bounds.height)))
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.reduced ? 0 : 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
        } completionHandler: { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + (isFar ? 0.15 : 0)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.reveal(rect, placement, tries: tries - 1, then: action)
                }
            }
        }
        sv.reflectScrolledClipView(clip)
    }

    private func handle(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .option, .shift, .control])
        // ← in the preview (→ right to left) hands the keyboard back to the list beside it.
        let towardList: UInt16 = NSApp.userInterfaceLayoutDirection == .rightToLeft ? 124 : 123
        if !standalone, mods.isEmpty, e.keyCode == towardList, let w = window {
            w.focusList()
            return true
        }
        guard let sv = enclosingScrollView else { return false }
        // Space presses the control that has the keyboard, as Tab gives it one with Keyboard Navigation on (CON-550).
        if e.keyCode == 49, let fr = window?.firstResponder, fr !== self, fr !== window, !(fr is NSTextView) {
            return false
        }
        opening = nil
        return sv.scrollAnimated(for: e, line: 96, arrows: true)
    }
}

extension NSScrollView {
    /// Scrolls for a key as a web page does, animated: ↑↓ by `line` (when `arrows`), ⌥↑↓, Page Up/Down and Space by a
    /// screen, ⌘↑↓, Home and End to the ends. False for any other key.
    func scrollAnimated(for e: NSEvent, line: CGFloat, arrows: Bool) -> Bool {
        guard let doc = documentView else { return false }
        let clip = contentView
        let mods = e.modifierFlags.intersection([.command, .option, .shift, .control])
        let page = max(40, clip.bounds.height - contentInsets.top - 48)
        let top = -contentInsets.top
        let bottom = doc.frame.height - clip.bounds.height
        let y = clip.bounds.origin.y
        let target: CGFloat
        switch (e.keyCode, mods) {
        case (125, []) where arrows: target = y + line  // ↓
        case (126, []) where arrows: target = y - line  // ↑
        case (125, .option) where arrows, (121, []),
            (49, []) where arrows:
            target = y + page  // ⌥↓, page down, space
        case (126, .option) where arrows, (116, []),
            (49, .shift) where arrows:
            target = y - page  // ⌥↑, page up, ⇧space
        case (125, .command) where arrows, (119, []): target = bottom  // ⌘↓, end
        case (126, .command) where arrows, (115, []): target = top  // ⌘↑, home
        default: return false
        }
        glide(to: target)
        return true
    }

    /// Scrolls to `y`, kept within the document, over 0.2 s or at once; a call while one runs takes it on from where it
    /// is. `then` runs where it lands.
    func glide(to y: CGFloat, animated: Bool = true, then: (@MainActor () -> Void)? = nil) {
        guard let doc = documentView else { return }
        let animated = animated && !Motion.reduced
        let clip = contentView
        let top = -contentInsets.top
        // SwiftUI's scroll views and tables are flipped: y grows downwards.
        let to = NSPoint(x: clip.bounds.origin.x, y: min(max(y, top), max(top, doc.frame.height - clip.bounds.height)))
        // From afar (End on a list of thousands), a glide set up and drew a screen of other rows every frame: it starts
        // a screen short of where it lands.
        let far = to.y - clip.bounds.origin.y
        if animated, abs(far) > 2 * clip.bounds.height {
            clip.scroll(to: NSPoint(x: to.x, y: to.y - (far > 0 ? clip.bounds.height : -clip.bounds.height)))
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = animated ? 0.2 : 0
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(to)
        } completionHandler: {
            MainActor.assumeIsolated { then?() }
        }
        reflectScrolledClipView(clip)
    }

    /// Scrolls the least that shows `rect()`, in the clip view's coordinates, with `room` to spare above and below it;
    /// nil stops. A table gives rows it has not laid out yet an estimated height, so where the scroll lands it looks
    /// again: on a list just loaded, rows a few steps past the edge counted 24 points high and the glide fell short.
    func reveal(_ rect: @escaping @MainActor () -> NSRect?, room: CGFloat, animated: Bool, tries: Int = 3) {
        guard tries > 0, let r = rect()?.insetBy(dx: 0, dy: -room) else { return }
        let clip = contentView.bounds
        let y: CGFloat
        if r.minY < clip.minY + contentInsets.top {
            y = r.minY - contentInsets.top
        } else if r.maxY > clip.maxY - contentInsets.bottom {
            y = r.maxY - clip.height + contentInsets.bottom
        } else {
            return
        }
        glide(to: y, animated: animated) { self.reveal(rect, room: room, animated: animated, tries: tries - 1) }
    }
}

extension NSWindow {
    /// Puts the keyboard on the preview column's page, as → from the list does.
    func focusPreviewPage() -> Bool {
        func find(_ v: NSView) -> PageKeyView? {
            if let p = v as? PageKeyView, !p.standalone { return p }
            for s in v.subviews { if let p = find(s) { return p } }
            return nil
        }
        guard let page = contentView.flatMap(find) else { return false }
        return makeFirstResponder(page)
    }
}
