import SwiftUI

extension Issue {
    /// A list row or a board card as one VoiceOver stop: what a glance at it tells, in the order it reads.
    func spokenLabel(site: String? = nil) -> String {
        [
            key, fields.summary, fields.status.name, fields.assignee?.displayName ?? String(localized: "Unassigned"),
            fields.priority?.name, fields.issuetype.name, site,
        ]
        .compactMap { $0 }.joined(separator: ", ")
    }
}

/// What VoiceOver says once Jira has answered a write: never when the optimistic edit first shows. The system voice
/// speaks it, and only while VoiceOver (or another assistive app) listens.
@MainActor enum Speech {
    case save, comment
    case transition(String)

    /// `name`: the issue's key, or "3 issues" for a selection.
    func confirmed(_ name: String) {
        switch self {
        case .save: Self.post(String(localized: "\(name) saved"))
        case .comment: Self.post(String(localized: "Comment sent on \(name)"))
        case .transition(let status): Self.post(String(localized: "\(name) moved to \(status)"))
        }
    }

    /// Jira's reason, by the issue's name. A write the app itself abandoned is not news.
    static func failed(_ name: String, _ error: any Error) {
        if !error.isCancelled { post("\(name) — \(error.localizedDescription)") }
    }

    static func refreshed(_ count: Int) { post(String(localized: "Refreshed. \(issues(count))")) }

    static func post(_ message: String) { sink(message) }

    /// Tests listen here.
    static var sink: (String) -> Void = { message in
        // On the window in front: VoiceOver drops an announcement posted on the app alone. High priority, or the
        // focused control's own description talks over the result of the press.
        NSAccessibility.post(
            element: NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

/// Reduce Motion: with the system's setting on, nothing travels. What slid, glided or folded is in its new place at
/// once, or fades there. With it off every site runs the animation it names.
@MainActor enum Motion {
    #if DEBUG
        /// CONDUCTOR_REDUCE_MOTION=1 turns it on for one launch; tests set it.
        static var forced = ProcessInfo.processInfo.environment["CONDUCTOR_REDUCE_MOTION"] != nil
    #else
        private static let forced = false
    #endif
    static var reduced: Bool { forced || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func animation(_ animation: Animation) -> Animation? { reduced ? nil : animation }
}
