import SwiftUI

/// The same QA switches apply to independent AppKit hosting views, including measured table rows.
enum DisplaySettings {
    #if DEBUG
        private static let arguments = Set(ProcessInfo.processInfo.arguments)
    #else
        private static let arguments: Set<String> = []
    #endif
    static let motion = arguments.contains("-ConductorReduceMotion")
    static let transparency = arguments.contains("-ConductorReduceTransparency")
    static let contrast = arguments.contains("-ConductorIncreaseContrast")
    static let differentiate = arguments.contains("-ConductorDifferentiateWithoutColor")

    @MainActor static var reduceMotion: Bool {
        motion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

extension EnvironmentValues {
    var reduceMotion: Bool { accessibilityReduceMotion || DisplaySettings.motion }
    var solidSurfaces: Bool { accessibilityReduceTransparency || DisplaySettings.transparency }
    var highContrast: Bool { colorSchemeContrast == .increased || DisplaySettings.contrast }
    var withoutColor: Bool { accessibilityDifferentiateWithoutColor || DisplaySettings.differentiate }
}

extension NSColor {
    /// Pick the higher WCAG contrast against the resolved accent, including yellow in either appearance.
    var selectionInk: NSColor {
        guard let rgb = usingColorSpace(.sRGB) else { return .alternateSelectedControlTextColor }
        func linear(_ v: CGFloat) -> CGFloat {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let luminance =
            0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
        return (luminance + 0.05) * (luminance + 0.05) >= 0.0525 ? .black : .white
    }
}

extension Color {
    static let selectionText = Color(
        nsColor: NSColor(name: nil) { appearance in
            var ink = NSColor.alternateSelectedControlTextColor
            appearance.performAsCurrentDrawingAppearance { ink = NSColor.selectedContentBackgroundColor.selectionInk }
            return ink
        })
    static let selectionBackground = Color(nsColor: .selectedContentBackgroundColor)
    static let warningText = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 1, green: 0.65, blue: 0.65, alpha: 1)
                : NSColor(srgbRed: 0.65, green: 0.06, blue: 0.1, alpha: 1)
        })
    static let supportingText = Color(nsColor: .labelColor).opacity(0.82)
}

/// A still symbol keeps the progress indicator's place and name when movement is disabled.
struct ActivityIndicator: View {
    @Environment(\.reduceMotion) private var reduceMotion
    @Environment(\.controlSize) private var size

    var body: some View {
        if reduceMotion {
            Image(systemName: "hourglass")
                .font(size == .mini ? .caption : size == .small ? .body : .title)
                .accessibilityLabel("Loading")
        } else {
            ProgressView().accessibilityLabel("Loading")
        }
    }
}

extension Issue {
    func spokenLabel(site: String? = nil) -> String {
        [
            key, fields.summary, fields.status.name, fields.assignee?.displayName ?? String(localized: "Unassigned"),
            fields.priority?.name, fields.issuetype.name, site,
        ]
        .compactMap { $0 }.joined(separator: ", ")
    }
}

/// Called at the completion of a request, never when the optimistic edit first appears.
@MainActor enum Speech {
    case save, comment
    case transition(String)
    case handled

    func confirmed(_ key: String) {
        switch self {
        case .save: Self.saved(key)
        case .comment: Self.post(String(localized: "Comment sent on \(key)"))
        case .transition(let status): Self.moved(key, to: status)
        case .handled: break
        }
    }

    static func post(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }

    static func saved(_ key: String) { post(String(localized: "\(key) saved")) }
    static func moved(_ key: String, to status: String) { post(String(localized: "\(key) moved to \(status)")) }
    static func failed(_ key: String, _ error: any Error) {
        guard !error.isCancelled else { return }
        post("\(key) — \(error.localizedDescription)")
    }
    static func refreshed(_ count: Int) { post(String(localized: "Refreshed. \(issues(count))")) }
}
