import SwiftUI

/// A window owns its own cooldown. One window coming forward must not consume another's return.
struct WindowRefresh: ViewModifier {
    enum Surface {
        case list, board, issue

        var tick: Duration? {
            switch self {
            case .issue: nil
            case .list: .seconds(3 * 60)
            case .board: .seconds(15 * 60)
            }
        }

        func scheduled(at tick: Int) -> Scope {
            switch self {
            case .issue: Scope(oauth: false, other: false)
            case .list: Scope(oauth: tick.isMultiple(of: 5), other: true)
            case .board: Scope(oauth: true, other: false)
            }
        }
    }

    struct Scope: Equatable {
        let oauth: Bool
        let other: Bool

        func includes(_ account: Account) -> Bool { account.oauth == nil ? other : oauth }
    }

    struct Schedule {
        var last: ContinuousClock.Instant?
        var pending: ContinuousClock.Instant?

        mutating func request(at now: ContinuousClock.Instant, active: Bool, activation: Bool) -> Bool {
            guard active else { return false }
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
    let refresh: @MainActor (Scope) -> Void
    @Environment(Session.self) private var session
    @Environment(\.scenePhase) private var phase
    @State private var schedule = Schedule()
    @State private var ticks = 0

    func body(content: Content) -> some View {
        content
            .onReceive(session.recoveredInBackground) { _ in
                if surface != .board { refresh(Scope(oauth: false, other: true)) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                request(activation: true, other: surface != .board)
            }
            // Restoring a minimized window need not activate the application.
            .onChange(of: phase) { old, new in
                if old == .background, new != .background { request(activation: false, other: false) }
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
            // Use one tick for both sign-ins so a unified list never starts competing reloads.
            .task {
                guard let period = surface.tick else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: period)
                    guard !Task.isCancelled else { return }
                    ticks += 1
                }
            }
            .onChange(of: ticks) {
                let scope = surface.scheduled(at: ticks)
                request(activation: false, other: scope.other, due: scope.oauth)
            }
    }

    private func request(activation: Bool, other: Bool, due: Bool = true) {
        let oauth = hasOAuth && due && schedule.request(at: .now, active: NSApp.isActive, activation: activation)
        if oauth || other { refresh(Scope(oauth: oauth, other: other)) }
    }
}
