import SwiftUI

enum AppZoom {
    static let key = "interfaceZoomPercent"
    static let range = 100...230

    static func percent(_ value: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, value))
    }

    static func scale(_ value: Int) -> CGFloat { CGFloat(percent(value)) / 100 }

    // A unified toolbar has a 52 pt row, a 36 pt control and 92 pt before the title.
    // Keep room for all actions in the smallest issue windows as the page keeps growing.
    static let toolbarLimit: CGFloat = 1.5
    static let controlSize: CGFloat = 36
    static func toolbarScale(_ scale: CGFloat) -> CGFloat { min(scale, toolbarLimit) }
    static func toolbarExtra(_ scale: CGFloat) -> CGFloat { (26 * (toolbarScale(scale) - 1)).rounded() * 2 }
    static func titleInset(_ scale: CGFloat) -> CGFloat { 92 * (toolbarScale(scale) - 1) }

    /// The widest list title that leaves the smallest window, 1100 points, room for its sidebar and preview. A longer
    /// one, a saved filter's or a project's, is cut short with "…" (CON-506).
    static let titleLimit: CGFloat = 370

    // The title is measured before zoom. Reserve the same 150 points for its
    // buttons and insets at the toolbar's scale, even for long translated titles.
    static func listWidth(title: CGFloat, scale: CGFloat) -> CGFloat {
        max(420 * scale, (title + 150) * toolbarScale(scale))
    }

    static func splitScale(width: CGFloat, title: CGFloat) -> CGFloat {
        let normal = width / 1000
        let toolbar = (title + 150) * toolbarScale(normal)
        guard toolbar > 420 * normal else { return max(1, normal) }
        // Sidebar and preview need 200 and 380 points. Above the toolbar
        // limit only those two columns keep growing.
        let fit = max(width / (580 + title + 150), (width - toolbar) / 580)
        return max(1, min(normal, fit))
    }

    /// When the seven issue actions crowd out search, trade the middle five
    /// for the editor while keeping Back and Refresh at the leading edge.
    static func compactSearchWidth(preview: CGFloat, scale: CGFloat) -> CGFloat? {
        let zoom = toolbarScale(scale)
        let room = (preview - 32) / zoom
        guard preview > 0, room < 7 * controlSize + (scale > 1 ? 325 : 240) else { return nil }
        // A scaled button can take another 8 pt on each side in its native slot.
        // Leave that space for Back and Refresh when a focused search shrinks.
        let padding: CGFloat = zoom > 1 ? 32 : 0
        return min(325, max(120, (preview - 32 - 2 * controlSize * zoom - padding).rounded(.down)))
    }

    /// Seed only a new installation. Existing installations already wrote the window
    /// restoration preference, even if they have never touched zoom.
    static func setInitialZoom(in defaults: UserDefaults, domain: String) {
        guard defaults.object(forKey: key) == nil,
            defaults.persistentDomain(forName: domain)?["NSQuitAlwaysKeepsWindows"] == nil
        else { return }
        // On macOS the reading-size slider changes this category while the preferred
        // body font stays 13 pt. Round to the same ten-percent steps as the View menu.
        let percent =
            switch defaults.string(forKey: "UIPreferredContentSizeCategoryName") {
            case "UICTContentSizeCategoryXL": 110
            case "UICTContentSizeCategoryXXL": 120
            case "UICTContentSizeCategoryXXXL": 130
            case "UICTContentSizeCategoryAccessibilityM": 150
            case "UICTContentSizeCategoryAccessibilityL": 180
            case "UICTContentSizeCategoryAccessibilityXL": 220
            case "UICTContentSizeCategoryAccessibilityXXL", "UICTContentSizeCategoryAccessibilityXXXL": range.upperBound
            default: 100
            }
        defaults.set(percent, forKey: key)
    }

    /// Content-sized windows must still fit above the Dock, including their title bar.
    static func fitting(_ scale: CGFloat, size: CGSize, limit: CGSize?) -> CGFloat {
        guard let limit, size.width > 0, size.height > 0 else { return scale }
        return max(1, min(scale, limit.width / size.width, limit.height / size.height))
    }
}

extension EnvironmentValues {
    @Entry var interfaceScale: CGFloat = 1
}

/// Propose the space left at this magnification so text wraps and scroll views
/// know the size of their viewport. Keep a single view identity while zooming.
private struct ZoomLayout: Layout {
    let scale: CGFloat
    let limit: CGSize?

    private func inner(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { $0 / scale }, height: proposal.height.map { $0 / scale })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // A page can have nothing to draw for a pass: a draft just deleted from its own window (CON-504).
        guard let page = subviews.first else { return .zero }
        let size = page.sizeThatFits(inner(proposal))
        let factor = AppZoom.fitting(scale, size: size, limit: limit)
        return CGSize(width: size.width * factor, height: size.height * factor)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: inner(proposal))
    }
}

private struct Magnification: GeometryEffect {
    let scale: CGFloat
    let limit: CGSize?

    func effectValue(size: CGSize) -> ProjectionTransform {
        let s = AppZoom.fitting(scale, size: size, limit: limit)
        return ProjectionTransform(CGAffineTransform(scaleX: s, y: s))
    }
}

private struct InterfaceZoom: ViewModifier {
    @AppStorage(AppZoom.key, store: .conductor) private var percent = 100
    @Environment(\.displayScale) private var pixels
    let factor: CGFloat?
    let fit: Bool

    func body(content: Content) -> some View {
        let scale = factor ?? AppZoom.scale(percent)
        let limit = fit && scale > 1 ? NSScreen.main?.visibleFrame.size : nil
        let size = limit.map { CGSize(width: $0.width, height: $0.height - 92) }
        ZoomLayout(scale: scale, limit: size) {
            content
                .environment(\.interfaceScale, scale)
                .environment(\.displayScale, pixels * scale)
                .modifier(Magnification(scale: scale, limit: size))
        }
        .background { if factor == nil && scale > 1 { ZoomResolution(scale: scale) } }
    }
}

/// SwiftUI sizes symbols from displayScale, but normally stretches already-drawn
/// labels. Draw those layers at their final resolution, including newly scrolled rows.
struct ZoomResolution: NSViewRepresentable {
    let scale: CGFloat
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.factor = scale
        DispatchQueue.main.async { [weak view] in view?.update() }
    }

    final class Probe: NSView {
        // NSView.window can still point at an NSWindow in dealloc. Take a weak
        // reference on attachment so teardown never schedules work on that window.
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self)
            observedWindow = window
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(update), name: NSWindow.didUpdateNotification, object: window)
        }

        var factor: CGFloat = 1
        private var accessory: NSTitlebarAccessoryViewController?
        private var diameter: CGFloat?
        private var centres: [ObjectIdentifier: CGFloat] = [:]

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window = observedWindow, newWindow !== window {
                DispatchQueue.main.async { [weak window] in
                    guard let window, let content = window.contentView else { return }
                    window.layoutIfNeeded()
                    Self.alignTop(in: content, pixel: 1 / window.backingScaleFactor)
                }
                NotificationCenter.default.removeObserver(self)
                layoutTitlebar(in: window, scale: 1)
                hits?.removeFromSuperview()
                hits = nil
                if let accessory, let i = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                    window.removeTitlebarAccessoryViewController(at: i)
                }
                accessory = nil
                if let searchFont { search?.font = searchFont }
                search?.focusRingType = .default
                focusRing.removeFromSuperlayer()
                searchFont = nil
                search = nil
                centres.removeAll()
                diameter = nil
            }
            super.viewWillMove(toWindow: newWindow)
        }

        /// Rounding the toolbar inset at successive zoom levels can leave a page
        /// one pixel below its starting point. Leave scrolled pages where they are.
        static func alignTop(in view: NSView, pixel: CGFloat) {
            guard let scroll = view as? NSScrollView else {
                for child in view.subviews { alignTop(in: child, pixel: pixel) }
                return
            }
            let clip = scroll.contentView
            let top = -scroll.contentInsets.top
            let distance = clip.bounds.minY - top
            guard clip.isFlipped, distance > 0, distance <= pixel else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: top))
            scroll.reflectScrolledClipView(clip)
        }

        // A glass control can now extend beyond its original toolbar slot. Let the actual
        // control handle clicks out to its visible edges. Leave window dragging alone.
        private var hits: ToolbarHits?
        private final class ToolbarHits: NSView {
            var controls: [NSView] = []
            override func hitTest(_ point: NSPoint) -> NSView? {
                for glass in controls where !glass.isHiddenOrHasHiddenAncestor {
                    guard let parent = glass.superview else { continue }
                    let local = parent.convert(point, from: superview)
                    if glass.frame.contains(local) { return glass.hitTest(local) }
                }
                return nil
            }
        }

        // A compact item animates its real width. Changing its coordinate system
        // mid-animation invalidates AppKit's constraints on every layout pass.
        // Leave the editor at the native width and fit its focus ring to the glass.
        private let focusRing = CALayer()

        // The toolbar changes its glass after the window's last update, including
        // the frame when the actions return. Correct that pass before it draws.
        @objc private func controlResized(_ notification: Notification) {
            guard #available(macOS 26, *), let glass = notification.object as? NSGlassEffectView,
                glass.frame.height == AppZoom.controlSize, let hits, hits.controls.contains(glass),
                let bar = hits.superview, !adjusting, factor > 1, AppZoom.toolbarExtra(factor) > 0
            else { return }
            resizeControls(in: bar, zoom: AppZoom.toolbarScale(factor))
        }
        private var adjusting = false

        // AppKit can restore its original radius at the end of the animation,
        // after laying out the returning items. Finish the whole group together.
        @objc private func finishSearchLayout() {
            guard #available(macOS 26, *), let hits else { return }
            for case let glass as NSGlassEffectView in hits.controls {
                // The presentation can be back at 18 pt even though the view
                // still reports the zoomed radius. Reset both in one pass.
                glass.cornerRadius = AppZoom.controlSize / 2
                glass.cornerRadius = glass.frame.height / 2
            }
        }

        private func refitControls() {
            guard #available(macOS 26, *) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let bar = self.hits?.superview else { return }
                self.resizeControls(in: bar, zoom: AppZoom.toolbarScale(self.factor))
            }
        }

        private func styleSearch(_ field: NSSearchField, in glass: NSView, compact: Bool, zoom: CGFloat) {
            if let searchFont {
                let size = searchFont.pointSize * (compact ? zoom : 1)
                if field.font?.pointSize != size { field.font = NSFontManager.shared.convert(searchFont, toSize: size) }
            }
            let ring: NSFocusRingType = compact && zoom > 1 ? .none : .default
            if field.focusRingType != ring { field.focusRingType = ring }
            guard ring == .none, field.frame.width >= 120, field.currentEditor() != nil,
                field.window?.isKeyWindow == true,
                let hits, let layer = hits.layer
            else {
                focusRing.removeFromSuperlayer()
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            focusRing.frame = glass.convert(glass.bounds, to: hits).insetBy(dx: -1.5, dy: -1.5)
            focusRing.cornerRadius = focusRing.bounds.height / 2
            focusRing.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
            focusRing.borderWidth = 3
            if focusRing.superlayer !== layer {
                layer.addSublayer(focusRing)
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.duration = 0.16
                focusRing.add(fade, forKey: "focus")
            }
            CATransaction.commit()
        }

        // SwiftUI gives our items their zoomed widths. AppKit still lays out the glass
        // and system controls at regular size, including after a resize or focus change.
        @available(macOS 26, *)
        private func resizeControls(in bar: NSView, zoom: CGFloat) {
            adjusting = true
            defer { adjusting = false }
            if hits == nil {
                let v = ToolbarHits(frame: bar.bounds)
                v.wantsLayer = true
                v.autoresizingMask = [.width, .height]
                bar.addSubview(v)
                hits = v
            }
            let previous = hits?.controls ?? []
            hits?.controls.removeAll(keepingCapacity: true)
            for case let group as NSGlassEffectContainerView in bar.subviews.flatMap(\.subviews) {
                let slots = (group.contentView?.subviews ?? []).filter {
                    abs($0.bounds.height - AppZoom.controlSize) < 1
                }
                for slot in slots {
                    guard let glass = slot.subviews.first(where: { $0 is NSGlassEffectView }) as? NSGlassEffectView,
                        let content = glass.contentView
                    else { continue }
                    hits?.controls.append(glass)
                    let rect = slot.bounds
                    let isSearch = search?.isDescendant(of: slot) == true
                    let compact =
                        isSearch
                        && search?.constraints.contains(where: { $0.identifier == SearchFieldTruncation.compactID })
                            == true
                    // A newly collapsed search item can include a 1 pt inset on each side.
                    let toggle = abs(rect.width - AppZoom.controlSize) <= (compact ? 2 : 0.5)
                    let field = isSearch && !toggle && !compact
                    var scale = zoom
                    if field {
                        // Search grows toward the preceding group, never over it.
                        let edge = slots.map(\.frame.maxX).filter { $0 < slot.frame.minX }.max() ?? 0
                        scale = max(1, min(zoom, (slot.frame.maxX - edge - 8) / rect.width))
                    }
                    let height = (AppZoom.controlSize * scale).rounded()
                    let width: CGFloat
                    if toggle {
                        width = height
                    } else if compact {
                        width = rect.width + height - rect.height
                    } else if field {
                        width = (rect.width.rounded() * scale * 2).rounded() / 2
                    } else {
                        width = rect.width
                    }
                    let frame =
                        scale == 1
                        ? rect
                        : CGRect(x: rect.width - width, y: (rect.height - height) / 2, width: width, height: height)
                    let changed = glass.frame != frame
                    if changed { glass.frame = frame }
                    if glass.cornerRadius != frame.height / 2 { glass.cornerRadius = frame.height / 2 }
                    if isSearch, let search {
                        styleSearch(search, in: glass, compact: compact, zoom: zoom)
                        if !toggle, let layer = content.layer, !CATransform3DIsIdentity(layer.sublayerTransform) {
                            layer.sublayerTransform = CATransform3DIdentity
                        }
                        if !field && abs(content.bounds.height - content.frame.height) > 0.01 {
                            content.setBoundsSize(content.frame.size)
                        }
                    }
                    if field {
                        // Scale the search editor, icon and focus ring in one coordinate system.
                        let contentFrame = CGRect(origin: .zero, size: frame.size)
                        if content.frame != contentFrame { content.frame = contentFrame }
                        let natural =
                            scale == 1
                            ? rect : CGRect(x: 0, y: 0, width: rect.width.rounded(), height: AppZoom.controlSize)
                        if content.bounds.origin != .zero || abs(content.bounds.width - natural.width) > 0.001
                            || abs(content.bounds.height - natural.height) > 0.001
                        {
                            content.bounds = natural
                        }
                        if changed {
                            search?.noteFocusRingMaskChanged()
                            search?.currentEditor()?.noteFocusRingMaskChanged()
                        }
                    } else if toggle {
                        centerToggle(content, height: height, scale: scale)
                    } else {
                        let origin = compact ? CGPoint(x: frame.minX / 2, y: frame.minY) : frame.origin
                        if content.bounds.origin != origin { content.setBoundsOrigin(origin) }
                    }
                }
            }
            if let controls = hits?.controls, controls != previous {
                if search != nil {
                    let finish = #selector(finishSearchLayout)
                    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: finish, object: nil)
                    perform(finish, with: nil, afterDelay: max(0.25, NSAnimationContext.current.duration))
                }
                let center = NotificationCenter.default
                for old in previous where !controls.contains(old) {
                    center.removeObserver(self, name: NSView.frameDidChangeNotification, object: old)
                }
                for control in controls where !previous.contains(control) {
                    center.addObserver(
                        self, selector: #selector(controlResized), name: NSView.frameDidChangeNotification,
                        object: control)
                }
            }
        }

        // Changing the native sidebar toggle's bounds size changes its intrinsic size
        // again on the next layout pass. Center its symbol independently of that pass.
        private func centerToggle(_ content: NSView, height: CGFloat, scale: CGFloat) {
            let inset = (AppZoom.controlSize - height) / 2
            let origin = CGPoint(x: inset, y: inset)
            if content.bounds.origin != origin { content.setBoundsOrigin(origin) }
            guard let layer = content.layer else { return }
            let shift = height * (scale - 1)
            let transform = CATransform3DMakeAffineTransform(
                CGAffineTransform(
                    translationX: (layer.anchorPoint.x - 0.5) * shift, y: (layer.anchorPoint.y - 0.5) * shift
                ).scaledBy(x: scale, y: scale))
            if !CATransform3DEqualToTransform(layer.sublayerTransform, transform) {
                layer.sublayerTransform = transform
            }
        }

        private static let toolbarView: AnyClass? = NSClassFromString("NSToolbarView")

        // A real titlebar accessory reserves the height in contentLayoutRect. Move
        // the existing row to its center, keeping native controls and keyboard access.
        private func layoutTitlebar(in window: NSWindow, scale: CGFloat) {
            guard let close = window.standardWindowButton(.closeButton), let bar = close.superview else { return }
            let zoom = AppZoom.toolbarScale(scale)
            let extra = AppZoom.toolbarExtra(scale)
            if scale > 1 && accessory == nil && window.toolbar != nil {
                let controller = NSTitlebarAccessoryViewController()
                controller.layoutAttribute = .bottom
                controller.automaticallyAdjustsSize = false
                controller.view = NSView(frame: .init(x: 0, y: 0, width: 1, height: extra))
                accessory = controller
                window.addTitlebarAccessoryViewController(controller)
            }
            if let accessory {
                if scale > 1 && accessory.view.frame.height != extra {
                    accessory.view.setFrameSize(CGSize(width: accessory.view.frame.width, height: extra))
                }
                if #available(macOS 26, *) {
                    resizeControls(in: bar, zoom: zoom)
                } else {
                    // This empty accessory reserves space only. Sequoia draws
                    // a separator above it, through the middle of the controls.
                    accessory.view.superview?.alphaValue = 0
                    if let searchFont, let search {
                        let size = searchFont.pointSize * zoom
                        if search.font?.pointSize != size {
                            search.font = NSFontManager.shared.convert(searchFont, toSize: size)
                        }
                    }
                }
                let dy = extra / 2
                if bar.bounds.minY != dy { bar.setBoundsOrigin(CGPoint(x: 0, y: dy)) }
            }
            let original = diameter ?? close.bounds.height
            diameter = original
            let side = original + 2 * ((zoom - 1) * original / 2).rounded()
            let leading = centres[ObjectIdentifier(close)] ?? close.frame.midX
            let offset = accessory == nil || scale == 1 ? 0 : max(0, 26 - leading)
            // The title bar holds the toolbar's row, the accessory and, in a window with tabs, the tab bar.
            let row = bar.subviews.first { view in Self.toolbarView.map(view.isKind) == true && !view.isHidden }
            for k in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(k) else { continue }
                let f = button.frame
                let id = ObjectIdentifier(button)
                let old = centres[id] ?? f.midX
                centres[id] = old
                let y =
                    accessory.map {
                        bar.frame.height - (row?.frame.height ?? bar.frame.height - $0.view.frame.height) / 2
                    } ?? f.midY
                if #available(macOS 26, *) {
                    let x = (old + offset) * zoom
                    let rect = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
                    if f != rect {
                        button.frame = rect
                        button.setBoundsSize(CGSize(width: original, height: original))
                    }
                } else {
                    // Sequoia draws a square when its native widget is resized.
                    // Scale the painted layer in place, clear of the sidebar toggle.
                    let x = leading + (old - leading) * min(zoom, 1.25)
                    let origin = CGPoint(x: x - f.width / 2, y: y - f.height / 2)
                    if f.origin != origin { button.setFrameOrigin(origin) }
                    guard let layer = button.layer else { continue }
                    let anchor = layer.anchorPoint
                    let transform = CGAffineTransform(
                        translationX: (anchor.x - 0.5) * f.width * (zoom - 1),
                        y: (anchor.y - 0.5) * f.height * (zoom - 1)
                    ).scaledBy(x: zoom, y: zoom)
                    if layer.affineTransform() != transform { layer.setAffineTransform(transform) }
                }
            }
        }

        private weak var search: NSSearchField?
        private var searchFont: NSFont?

        @objc func update() {
            guard factor > 1, let window = observedWindow else { return }
            if search?.window !== window {
                search = window.toolbar?.items.lazy.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first
                searchFont = search?.font
            }
            layoutTitlebar(in: window, scale: factor)
            // AppKit can finish laying out a focused field after the window update.
            if search != nil { refitControls() }
            if let body = window.contentView?.layer { sharpen(body, in: window) }
            if let toolbar = window.standardWindowButton(.closeButton)?.superview?.layer {
                sharpen(toolbar, in: window)
            }
        }

        private func sharpen(_ root: CALayer, in window: NSWindow) {
            func sharpen(_ layer: CALayer) {
                if layer.contentsGravity == .topLeft, !(layer.delegate is NSView) {
                    let scale =
                        layer.convert(CGRect(x: 0, y: 0, width: 1, height: 1), to: root).width
                        * window.backingScaleFactor
                    if scale > window.backingScaleFactor, abs(layer.contentsScale - scale) > 0.01 {
                        layer.contentsScale = scale
                        layer.setNeedsDisplay()
                    }
                }
                layer.sublayers?.forEach(sharpen)
            }
            sharpen(root)
        }
    }
}

extension View {
    func interfaceZoom(_ factor: CGFloat? = nil, fit: Bool = false) -> some View {
        modifier(InterfaceZoom(factor: factor, fit: fit))
    }
}

/// AppKit remembers the physical divider positions on quit. Restore the reader's
/// widths as zoom decreases, including across launches, and leave the preview room.
struct ZoomDividers: NSViewRepresentable {
    let scale: CGFloat
    let minimum: CGFloat
    @SceneStorage("zoom.sidebar") private var sidebar = 0.0
    @SceneStorage("zoom.list") private var list = 0.0

    final class Probe: NSView {
        var previous: CGFloat = 1
        var split: NSSplitView? {
            var parent = superview
            while let view = parent {
                if let split = view as? NSSplitView { return split }
                parent = view.superview
            }
            return nil
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        guard scale != view.previous else { return }
        view.previous = scale
        let before = view.split?.arrangedSubviews.map { $0.frame.width }
        DispatchQueue.main.async { [weak view] in
            guard let view, view.previous == scale, let split = view.split, split.arrangedSubviews.count == 3 else {
                return
            }
            let columns = split.arrangedSubviews
            if sidebar == 0, let before, before.count == 3 {
                sidebar = before[0]
                list = before[1]
            }
            let room = split.bounds.width - 380 * scale
            let sideWidth = min(max(sidebar, 200 * scale), room - minimum)
            let listWidth = min(max(list, minimum), room - sideWidth)
            if !split.isSubviewCollapsed(columns[0]) { split.setPosition(sideWidth, ofDividerAt: 0) }
            split.setPosition(columns[1].frame.minX + listWidth, ofDividerAt: 1)
            if scale == 1 {
                sidebar = 0
                list = 0
            }
        }
    }
}

extension View {
    // Sequoia caches the native controls at 100%. Give SwiftUI a separate
    // branch for the scaled controls, keeping the same customization IDs.
    func zoomableToolbar<Items: CustomizableToolbarContent>(
        id: String, scale: CGFloat, @ToolbarContentBuilder items: (CGFloat) -> Items
    ) -> some View {
        toolbar(id: id) {
            if scale > 1 {
                items(AppZoom.toolbarScale(scale))
            } else {
                items(1)
            }
        }
    }

    /// Keep the native slot centered in the row. The glass grows around that center.
    @ViewBuilder func toolbarZoom(_ scale: CGFloat, limit: CGFloat = AppZoom.toolbarLimit) -> some View {
        if scale > 1 {
            self.fixedSize().interfaceZoom(min(scale, limit)).frame(height: AppZoom.controlSize)
        } else {
            self
        }
    }

    @ViewBuilder func toolbarIcon(_ scale: CGFloat) -> some View {
        if scale > 1 {
            let factor = AppZoom.toolbarScale(scale)
            self.buttonStyle(ZoomIconButton(scale: factor)).labelStyle(.iconOnly)
        } else {
            self
        }
    }
}

private struct ZoomTitle: ViewModifier {
    @Environment(\.interfaceScale) private var scale
    let title: Text

    func body(content: Content) -> some View {
        content.navigationTitle(title)
            .toolbar(removing: scale > 1 ? .title : nil)
            .toolbar {
                if scale > 1 {
                    ToolbarItem(placement: .navigation) {
                        title.font(.system(size: 13 * AppZoom.toolbarScale(scale), weight: .bold)).lineLimit(1).padding(
                            .leading, AppZoom.titleInset(scale))
                    }.glassTitle()
                }
            }
    }
}

extension View {
    func zoomTitle(_ title: Text) -> some View { modifier(ZoomTitle(title: title)) }
}

private struct ZoomIconButton: ButtonStyle {
    let scale: CGFloat
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 16 * scale))
            .frame(width: AppZoom.controlSize * scale, height: AppZoom.controlSize).contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.55 : 1) : 0.4)
    }
}
