import SwiftUI

extension Status {
    var isDone: Bool { statusCategory.key == "done" }
}

/// A local transition belongs to the account's write, never to a particular incarnation of a list row.
/// A reload, a second window or undo can display Done, but none of them can start another gesture.
@MainActor @Observable final class IssueCompletion {
    let previous: Status
    private weak var window: NSWindow?
    private(set) var start: Date?
    private(set) var ended = false
    static let duration = 0.38

    init(_ previous: Status) {
        self.previous = previous
        window = NSApp.mainWindow
    }

    func begin() { start = .now }
    func end() { ended = true }
    var inFront: Bool { window === NSApp.mainWindow }

    static func tick() {
        guard NSApp.isActive else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

/// All surfaces read one clock. A row reattached halfway through the stroke rejoins it there.
private struct CompletionFrames<Content: View>: View {
    let moment: IssueCompletion
    @ViewBuilder var content: (Double) -> Content
    @Environment(\.appearsActive) private var active

    var body: some View {
        if let start = moment.start {
            if active && moment.inFront {
                TimelineView(.animation) { frame in
                    content(min(1, max(0, frame.date.timeIntervalSince(start) / IssueCompletion.duration)))
                }
            } else {
                content(1)
            }
        } else {
            content(0)
        }
    }
}

private func ease(_ t: Double, _ from: Double, _ to: Double) -> Double {
    let x = min(1, max(0, (t - from) / (to - from)))
    return x * x * (3 - 2 * x)
}

private struct DoneStroke: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.width * 0.34, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
    }
}

private struct DoneMark: View {
    var progress: Double = 1

    var body: some View {
        DoneStroke().trim(from: 0, to: ease(progress, 0.21, 1))
            .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: 10, height: 7).padding(.horizontal, 1)
            .accessibilityHidden(true)
    }
}

/// Natural widths, including custom Jira status names, localization and text scaling. Only the capsule
/// changes width, and its height stays the same as the resting text.
private struct PillWidth: Layout {
    let fraction: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let a = subviews[0].sizeThatFits(.unspecified)
        let b = subviews[1].sizeThatFits(.unspecified)
        return CGSize(width: a.width + (b.width - a.width) * fraction, height: max(a.height, b.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for label in subviews {
            label.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
        }
    }
}

struct StatusPill: View {
    let status: Status
    var completion: IssueCompletion?
    @Environment(\.backgroundProminence) private var prominence

    private func tint(_ status: Status) -> Color {
        prominence == .increased ? .selectionText : status.statusCategory.color
    }

    private func label(_ status: Status, progress: Double = 1) -> some View {
        HStack(spacing: 4) {
            if status.isDone { DoneMark(progress: progress) }
            Text(status.name).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
    }

    var body: some View {
        let opacity = prominence == .increased ? 0.28 : 0.16
        Group {
            if let completion, !completion.ended, status.isDone {
                CompletionFrames(moment: completion) { progress in
                    let width = ease(progress, 0, 0.7)
                    let ink = tint(completion.previous).mix(with: tint(status), by: width)
                    let leaving = ease(progress, 0, 0.3)
                    let entering = ease(progress, 0.2, 0.63)
                    PillWidth(fraction: width) {
                        label(completion.previous).offset(y: -5 * leaving).opacity(1 - leaving)
                            .accessibilityHidden(true)
                        label(status, progress: progress).offset(y: 5 * (1 - entering)).opacity(entering)
                    }
                    .foregroundStyle(ink).clipped()
                    .background(ink.opacity(opacity), in: .capsule)
                    .scaleEffect(1 + 0.04 * sin(.pi * ease(progress, 0.45, 1)))
                }
            } else {
                label(status).foregroundStyle(tint(status)).background(tint(status).opacity(opacity), in: .capsule)
            }
        }
        .inactiveDim()
    }
}

/// Reveal the system's own strike so it follows wrapped text, font changes and writing direction.
struct CompletionTitle: ViewModifier {
    let done: Bool
    let completion: IssueCompletion?
    let selected: Bool
    let dim: Color

    func body(content: Content) -> some View {
        let ink: Color = selected ? .selectionText : .primary
        if let completion, !completion.ended, done {
            CompletionFrames(moment: completion) { progress in
                let t = ease(progress, 0.2, 1)
                content
                    .mask { Rectangle().scaleEffect(x: 1 - t, anchor: .trailing) }
                    .overlay(alignment: .leading) {
                        content.strikethrough()
                            .mask { Rectangle().scaleEffect(x: t, anchor: .leading) }
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(ink.mix(with: dim, by: t))
            }
        } else {
            content.strikethrough(done).foregroundStyle(done ? dim : ink)
        }
    }
}

struct BoardDoneMark: View {
    var completion: IssueCompletion?

    var body: some View {
        if let completion, !completion.ended {
            CompletionFrames(moment: completion) { DoneMark(progress: $0) }
        } else {
            DoneMark()
        }
    }
}
