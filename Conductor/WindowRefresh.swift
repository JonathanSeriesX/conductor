import SwiftUI

/// A window owns its own cooldown. One window coming forward must not consume another's return.
struct WindowRefresh: ViewModifier {
    enum Surface {
        case list, board, issue

        // One clock for both sign-ins so a unified list never starts competing reloads.
        var tick: Duration { self == .board ? .seconds(15 * 60) : .seconds(60) }

        func scheduled(at tick: Int) -> Scope {
            switch self {
            case .issue: Scope(oauth: tick.isMultiple(of: 2), other: true)
            case .list: Scope(oauth: tick.isMultiple(of: 10), other: tick.isMultiple(of: 3))
            case .board: Scope(oauth: true, other: false)
            }
        }
    }

    struct Scope: Equatable {
        let oauth: Bool
        let other: Bool
        var returning = false

        @MainActor func includes(_ account: Account) -> Bool {
            (account.oauth == nil ? other : oauth) && !Quota.shared.holds(account.id)
        }
    }

    struct Schedule {
        var last: ContinuousClock.Instant?
        var pending: ContinuousClock.Instant?

        mutating func request(at now: ContinuousClock.Instant, active: Bool, visible: Bool, activation: Bool) -> Bool {
            guard active, visible else { return false }
            if let last, now < last + .seconds(15) {
                if activation { pending = last + .seconds(15) }
                return false
            }
            pending = nil
            last = now
            return true
        }
    }

    let surface: Surface
    let hasOAuth: Bool
    var cycle: String? = nil
    var manual = 0
    var isActive: @MainActor () -> Bool = { NSApp.isActive }
    let refresh: @MainActor (Scope) -> Void
    @Environment(Session.self) private var session
    @State private var schedule = Schedule()
    @State private var visible: Bool?
    @State private var ticks = 0

    func body(content: Content) -> some View {
        content
            .background {
                if hasOAuth { WindowVisibility(visible: $visible) }
            }
            .onReceive(session.recoveredInBackground) { _ in
                if surface != .board { refresh(Scope(oauth: false, other: true, returning: true)) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                request(activation: true, other: surface != .board)
            }
            // Uncovering a window need not activate the application. Its first appearance already loads it.
            .onChange(of: visible) { old, new in
                if new == false { schedule.pending = nil }
                if old == false, new == true { request(activation: true, other: false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                schedule.pending = nil
            }
            // Rapid switches cost one check at the end of the cooldown, even if the user then stays in the app.
            .task(id: schedule.pending) {
                guard let pending = schedule.pending else { return }
                try? await Task.sleep(until: pending, clock: .continuous)
                guard !Task.isCancelled else { return }
                request(activation: true, other: false)
            }
            // A manual refresh also covers any check queued when the window came back.
            .onChange(of: manual) { schedule = Schedule(last: .now) }
            .task(id: [cycle, String(manual)]) {
                ticks = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: surface.tick)
                    guard !Task.isCancelled else { return }
                    ticks += 1
                }
            }
            .onChange(of: ticks) {
                guard ticks > 0 else { return }
                let scope = surface.scheduled(at: ticks)
                let other = scope.other && (surface == .list || (!hasOAuth && isActive()))
                request(activation: false, other: other, due: scope.oauth)
            }
    }

    private func request(activation: Bool, other: Bool, due: Bool = true) {
        let oauth =
            hasOAuth && due
            && schedule.request(
                at: .now, active: isActive(), visible: visible == true, activation: activation)
        if oauth || other { refresh(Scope(oauth: oauth, other: other, returning: activation)) }
    }
}

/// Scene phase alone cannot distinguish a covered window from one still visible beside the key window.
private struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool?

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.visible = $visible }

    final class Probe: NSView {
        var visible: Binding<Bool?>?
        private var update: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            update?.cancel()
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(changed), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            changed()
        }

        @objc private func changed() {
            update?.cancel()
            update = Task { [weak self] in
                // While ordering windows, AppKit briefly reports even fully covered windows as visible.
                // Hide immediately, but wait for the initial reading and any reveal to settle.
                if self?.visible?.wrappedValue == nil || self?.window?.occlusionState.contains(.visible) == true {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled, let self, let window else { return }
                visible?.wrappedValue = window.occlusionState.contains(.visible) && !window.isMiniaturized
            }
        }
    }
}
