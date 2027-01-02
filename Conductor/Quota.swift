import Combine
import SwiftUI
import Synchronization

/// The accounts whose requests Jira Cloud turns away until its hourly quota for the app starts again (CON-459). Set by
/// the refusal that says so and ended by the next request Jira takes. Neither offline nor signed out: what is on screen
/// stays, `QuotaBanners` says why it may be old, and nothing automatic asks before the time Jira gave.
@MainActor @Observable
final class Quota {
    nonisolated static let shared = Quota()
    nonisolated init() {}

    struct Pause: Equatable {
        /// When Jira takes requests again; nil when it did not say.
        let resumes: Date?
    }
    private(set) var pauses: [UUID: Pause] = [:]
    /// An account that just ran out, or is just back.
    let changed = PassthroughSubject<UUID, Never>()
    /// When the next automatic request may go: five minutes on where Jira gave no time.
    @ObservationIgnored private var due: [UUID: Date] = [:]
    /// Read on the caller's thread, as `Connectivity` does: every answer asks.
    private nonisolated let refusals = Mutex<[UUID: ContinuousClock.Instant]>([:])

    /// Jira names the limit in the 429 itself: "jira-quota-global-based" or "jira-quota-tenant-based", where a passing
    /// burst is "jira-burst-based" or "jira-per-issue-on-write"
    /// (developer.atlassian.com/cloud/jira/platform/rate-limiting).
    nonisolated static func isExhausted(_ response: HTTPURLResponse?) -> Bool {
        response?.statusCode == 429
            && response?.value(forHTTPHeaderField: "RateLimit-Reason")?.hasPrefix("jira-quota-") == true
    }

    /// The quota starts again every hour, so a reset further off or already past is this Mac's clock being wrong. The
    /// wait needs no clock; to the whole minute, as it is shown, and never earlier than Jira asks.
    nonisolated static func resumes(_ response: HTTPURLResponse?, now: Date = .now) -> Date? {
        if let reset = response?.value(forHTTPHeaderField: "X-RateLimit-Reset")
            .flatMap({ try? Date($0, strategy: .iso8601) }), reset > now, reset <= now + 3600
        {
            return reset
        }
        guard let wait = response?.value(forHTTPHeaderField: "Retry-After").flatMap({ Int($0) }),
            (1...86_400).contains(wait)
        else { return nil }
        let end = (now + Double(wait)).timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (end / 60).rounded(.up) * 60)
    }

    func refused(_ id: UUID, until date: Date?) {
        refusals.withLock { $0[id] = .now }
        // A refusal without a time leaves the one Jira gave before.
        let resumes = date ?? pauses[id]?.resumes.flatMap { $0 > .now ? $0 : nil }
        due[id] = resumes ?? .now + 300
        let (old, new) = (pauses[id], Pause(resumes: resumes))
        guard old != new else { return }
        pauses[id] = new
        if old == nil { changed.send(id) }
    }

    /// `sent`: an answer to a request from before the refusal is no news.
    nonisolated func answered(_ id: UUID, sent: ContinuousClock.Instant) async {
        if refusals.withLock({ $0[id].map { $0 <= sent } == true }) { await resume(id) }
    }

    func resume(_ id: UUID) {
        refusals.withLock { $0[id] = nil }
        due[id] = nil
        if pauses.removeValue(forKey: id) != nil { changed.send(id) }
    }

    /// Whether an automatic request of the account is to wait. What the user asks for goes out all the same.
    func holds(_ id: UUID) -> Bool { due[id].map { $0 > .now } ?? false }
}

/// A strip at the bottom of a window for each account it shows that is out of quota. It has no close button: it goes
/// when Jira answers again. At the bottom, as the sidebar's Working Offline, so nothing above it moves.
struct QuotaBanners: View {
    /// The Outbox itself shows what waits, and needs no button to it.
    var inOutbox = false
    let shows: (UUID) -> Bool
    @Environment(Session.self) private var session

    var body: some View {
        let paused = session.accounts.filter { Quota.shared.pauses[$0.id] != nil && shows($0.id) }
        VStack(spacing: 0) {
            ForEach(paused) { QuotaBanner(account: $0, inOutbox: inOutbox).transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.2), value: paused.map(\.id))
    }
}

struct QuotaBanner: View {
    let account: Account
    let inOutbox: Bool
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    /// "Updates for Work are paused until 15:00." Without the time once it is past, until Jira answers.
    static func paused(_ name: String, resumes: Date?, now: Date = .now) -> String {
        guard let resumes, resumes > now else { return String(localized: "Updates for \(name) are paused.") }
        let time = resumes.formatted(date: .omitted, time: .shortened)
        return String(localized: "Updates for \(name) are paused until \(time).")
    }

    static func text(_ name: String, resumes: Date?, unsent: Int, now: Date = .now) -> String {
        var parts = [
            paused(name, resumes: resumes, now: now), JiraError.quotaReason,
            String(localized: "What you see may be out of date."),
        ]
        if unsent > 0 { parts.append(String(localized: "\(unsent) items are waiting in the Outbox.")) }
        return parts.joined(separator: " ")
    }

    var body: some View {
        let unsent = inOutbox ? [] : Outbox.shared.items.filter { $0.accountID == account.id }
        HStack(spacing: 10) {
            // Once a minute is enough to drop a time that has passed.
            TimelineView(.everyMinute) { now in
                Label {
                    Text(
                        verbatim: Self.text(
                            session.distinctName(account), resumes: Quota.shared.pauses[account.id]?.resumes,
                            unsent: unsent.count, now: now.date)
                    )
                    .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "hourglass").foregroundStyle(Color.draftInk(scheme))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let first = unsent.first {
                Button("Open Outbox") {
                    session.outboxRequested = first.id
                    showMain(openWindow)
                }
                .glassButton().controlSize(.small).fixedSize()
            }
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 7)
        // No further than the strip: in the list column the colour ran on under the sidebar and tinted its foot.
        .background(.orange.opacity(contrast == .increased ? 0.25 : 0.14), ignoresSafeAreaEdges: [])
        // Rows and cards scroll under it.
        .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: [])
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
    }
}
