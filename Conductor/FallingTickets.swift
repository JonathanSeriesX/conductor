import SwiftUI

/// The preview already names every selected issue. This illustration only deals the top fifteen.
struct FallingTickets: View {
    let tickets: [SelectionTicket]
    @State private var slots = TicketSlots()

    var body: some View {
        let visible = tickets.prefix(TicketSlots.limit)
        let next = slots.placing(visible.map(\.id))
        GeometryReader { proxy in
            let scale = min(1, proxy.size.width / 420, proxy.size.height / 164)
            ZStack {
                ForEach(visible) { ticket in
                    if let place = next.places[ticket.id] {
                        PaperTicket(ticket: ticket, place: place)
                    }
                }
            }
            .frame(width: 468, height: 164)
            .scaleEffect(scale)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .onChange(of: next, initial: true) { slots = next }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Removing a ticket frees its landing spot, without moving any of the papers underneath.
struct TicketSlots: Equatable {
    static let limit = Throw.poses.count

    struct Place: Equatable {
        let index: Int
        let delay: Double
    }
    private(set) var places: [IssueTarget: Place] = [:]

    func placing(_ targets: [IssueTarget]) -> Self {
        let visible = targets.prefix(Self.limit)
        let keep = Set(visible)
        var next = self
        next.places = places.filter { keep.contains($0.key) }
        let occupied = Set(next.places.values.map(\.index))
        let free = Throw.poses.indices.filter { !occupied.contains($0) }
        let added = visible.filter { places[$0] == nil }
        let spacing = added.count <= 2 ? 0.145 : added.count == 3 ? 0.11 : 0.083
        for (i, target) in added.enumerated() {
            next.places[target] = Place(index: free[i], delay: Double(i) * spacing)
        }
        return next
    }
}

private struct PaperTicket: View {
    let ticket: SelectionTicket
    let place: TicketSlots.Place
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landed = false

    private static let outline: Path = {
        var paper = Path(roundedRect: CGRect(x: 0, y: 0, width: 116, height: 64), cornerRadius: 8)
        for x in [0.0, 116.0] {
            paper = paper.subtracting(Path(ellipseIn: CGRect(x: x - 4.5, y: 27.5, width: 9, height: 9)))
        }
        return paper
    }()

    var body: some View {
        let color = ticket.color
        let still = reduceMotion || Motion.reduced
        let duration = Throw.poses[place.index].duration
        LinearGradient(
            colors: [color.mix(with: .white, by: 0.23), color, color.mix(with: .black, by: 0.2)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .frame(width: 116, height: 64)
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.15)).frame(width: 21)
                .overlay(alignment: .trailing) {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 4))
                        p.addLine(to: CGPoint(x: 0, y: 60))
                    }
                    .stroke(
                        .white.opacity(0.78), style: StrokeStyle(lineWidth: 1.05, lineCap: .round, dash: [2.15, 3.75])
                    )
                    .frame(width: 1)
                }
        }
        .overlay {
            VStack(spacing: 2) {
                Text(verbatim: ticket.id.key).font(.system(size: 16, weight: .bold, design: .monospaced))
                Text(verbatim: ticket.account).font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.65)
            .frame(width: 83).padding(.leading, 20)
        }
        .overlay(Self.outline.stroke(.white.opacity(0.6), lineWidth: 1.7))
        .clipShape(Self.outline)
        .compositingGroup()
        .modifier(Throw(index: place.index, elapsed: landed || still ? duration : 0))
        .onAppear {
            guard !landed, !still else {
                landed = true
                return
            }
            withAnimation(.linear(duration: duration).delay(place.delay)) { landed = true }
        }
    }
}

private nonisolated struct Throw: ViewModifier, Animatable {
    // Landing positions in the preview's 468 × 164 point drawing space, relative to its top centre.
    struct Pose {
        let x, y, angle, drift, flight: Double
        var duration: Double { flight + 0.32 }

        init(_ x: Double, _ y: Double, _ angle: Double, _ drift: Double, _ speed: Double) {
            (self.x, self.y, self.angle, self.drift, flight) = (x, y, angle, drift, 0.52 * speed)
        }
    }

    static let poses = [
        Pose(-50, 98, -15, -44, 0.86), Pose(49, 86, 12.5, 53, 0.96), Pose(-4, 94, -6.5, -47, 0.9),
        Pose(84, 97, 19.5, -58, 0.98), Pose(-92, 79, -10, 84, 1.05), Pose(-30, 70, 6, -65, 0.89),
        Pose(40, 106, -16, 48, 1.01), Pose(-135, 94, -22, 63, 0.92), Pose(123, 72, 13, -70, 0.92),
        Pose(-47, 109, 8, 45, 1.08), Pose(5, 62, 15, -52, 0.89), Pose(110, 106, -11, 48, 1),
        Pose(-106, 67, 12, -47, 1.04), Pose(52, 79, 24, -39, 0.88), Pose(-7, 96, -8, 68, 1.03),
    ]

    let index: Int
    var elapsed: Double
    var animatableData: Double {
        get { elapsed }
        set { elapsed = newValue }
    }

    func body(content: Content) -> some View {
        let pose = Self.poses[index]
        let u = min(1, max(0, elapsed / pose.flight))
        let reveal = min(1, u / 0.22)
        let height = 1 - pow(u, 1.67)
        let twist = sin(.pi * (1.61 * u + Double(index) * 0.33))
        let flutter = sin(.pi * (2.7 * u + Double(index) * 0.71))
        let zoom = 1 + 0.19 * height

        // As one edge touches down, let the other rock once and the whole ticket skid to a stop.
        let since = max(0, elapsed - pose.flight)
        let t = min(1, since / 0.145)
        let bounce = sin(.pi * t) * pow(1 - t, 1.2)
        let slip = (pose.drift < 0 ? -1.0 : 1.0) * exp(-18 * since) * cos(23 * since)
        let pitch = cos((0.6 * flutter + 0.38) * height + 0.12 * bounce)
        let roll = cos((0.64 * twist + 0.1) * height + 0.09 * bounce)
        let angle = pose.angle + (pose.drift * 0.52 + 18 * twist) * height + 3.1 * slip
        let x = pose.x + (pose.drift + 25 * twist) * height - 5 * slip
        let y = pose.y - 82 - (153 - 9 * flutter) * height - 8 * bounce
        return
            content
            .scaleEffect(x: roll * zoom, y: pitch * zoom)
            .rotationEffect(.degrees(angle))
            .shadow(
                color: .black.opacity(0.28 - 0.11 * height), radius: 5 + height * 24 + bounce * 5,
                x: 2 * height, y: 3 + 22 * height + 4 * bounce
            )
            .offset(x: x, y: y)
            .opacity(reveal * reveal * (3 - 2 * reveal))
    }
}
