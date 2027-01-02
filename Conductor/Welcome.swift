import ImageIO
import SwiftUI

struct FirstSignInWelcome: ViewModifier {
    let main: MainWindow
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var presenting = false

    func body(content: Content) -> some View {
        content
            .overlay {
                ZStack {
                    if presenting && !reduceTransparency {
                        Rectangle().fill(.ultraThinMaterial).ignoresSafeArea().accessibilityHidden(true)
                    }
                }
                .animation(Motion.animation(.easeInOut(duration: 0.28)), value: presenting)
            }
            .sheet(isPresented: $presenting) {
                Welcome().interfaceZoom(fit: true).presentationSizing(.fitted)
            }
            .onChange(of: session.isSignedIn, initial: true) { _, signedIn in
                if signedIn, main.isFront, session.takeWelcome() { presenting = true }
            }
    }
}

private struct Welcome: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tearing = false

    var body: some View {
        VStack(spacing: 0) {
            WelcomeTickets(elapsed: tearing ? WelcomeTickets.duration : 0)
                .frame(maxWidth: .infinity)
                .frame(height: 190)
                .accessibilityHidden(true)
            Text("Welcome to Conductor")
                .font(.system(size: 26, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 16) {
                Label("See all your Jira accounts in one place.", systemImage: "person.2")
                Label("Browse issues like mail in your inbox.", systemImage: "tray.full")
                Label("Find issues by key or title in Spotlight.", systemImage: "magnifyingglass")
            }
            .font(.system(size: 14.5))
            .labelStyle(Tip())
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 28)
            startButton.keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 34)
        .padding(.top, 6)
        .padding(.bottom, 30)
        .frame(width: 456)
        .background(Color(nsColor: .controlBackgroundColor))
        .onExitCommand { dismiss() }
    }

    @ViewBuilder private var startButton: some View {
        let button = Button(action: getStarted) {
            Text("Get Started").font(.system(size: 15, weight: .semibold)).frame(minWidth: 162, minHeight: 24)
        }
        if #available(macOS 26, *) {
            button.controlSize(.extraLarge).buttonBorderShape(.capsule).glassButton(prominent: true)
        } else {
            button.buttonStyle(StartButton())
        }
    }

    private struct StartButton: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(.white)
                .padding(.horizontal, 19)
                .frame(minWidth: 200, minHeight: 38)
                .background(.tint, in: Capsule())
                .contentShape(Capsule())
                .brightness(configuration.isPressed ? -0.10 : 0)
                .scaleEffect(configuration.isPressed && !Motion.reduced ? 0.97 : 1)
                .animation(Motion.animation(.easeOut(duration: 0.10)), value: configuration.isPressed)
        }
    }

    private struct Tip: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 14) {
                configuration.icon.font(.system(size: 16, weight: .medium)).foregroundStyle(.tint).frame(width: 24)
                configuration.title
            }
        }
    }

    private func getStarted() {
        guard !tearing else { return }
        guard !Motion.reduced else {
            dismiss()
            return
        }
        withAnimation(.linear(duration: WelcomeTickets.duration)) {
            tearing = true
        } completion: {
            dismiss()
        }
    }
}

/// The icon's three original layers share a 400-point drawing space. Each stub pivots about the last
/// perforation until the paper gives way, then travels independently while the rest of the ticket settles.
nonisolated struct WelcomeTickets: View, Animatable {
    static let duration = 0.94
    var elapsed: Double
    var animatableData: Double {
        get { elapsed }
        set { elapsed = newValue }
    }

    var body: some View {
        Canvas { context, size in
            context.translateBy(x: size.width / 2 + 9 * ease((elapsed - 0.35) / 0.55), y: size.height / 2)
            context.scaleBy(x: 0.46, y: 0.46)
            context.translateBy(x: -200, y: -200)
            for (index, ticket) in Self.tickets.enumerated() {
                let time = elapsed - Double(2 - index) * 0.092
                ticket.draw(in: context, index: Double(index), time: time)
            }
        }
        .shadow(color: .black.opacity(0.20), radius: 4, y: 2)
    }

    private static let tickets = [
        Ticket("Back", from: CGPoint(x: 252, y: 63), to: CGPoint(x: 285, y: 201)),
        Ticket("Middle", from: CGPoint(x: 298, y: 119), to: CGPoint(x: 290, y: 268)),
        Ticket("Front", from: CGPoint(x: 324, y: 193), to: CGPoint(x: 281, y: 338)),
    ].compactMap { $0 }

    private struct Ticket {
        let image: Image
        let stub: Path
        let pivot: CGPoint

        init?(_ name: String, from top: CGPoint, to bottom: CGPoint) {
            // These are loose icon layers, not asset catalog entries. Decode only the pixels needed at 2× and max zoom.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 850,
            ]
            guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
                let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let layer = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { return nil }
            image = Image(decorative: layer, scale: 2)
            pivot = bottom
            stub = Path { path in
                path.move(to: CGPoint(x: top.x, y: 0))
                for i in 0...54 {
                    let t = Double(i) / 54
                    let edge = sin(Double(i) * 2.1) * 1.45 + sin(Double(i) * 3.76) * 1.95
                    path.addLine(
                        to: CGPoint(x: top.x + (bottom.x - top.x) * t + edge, y: top.y + (bottom.y - top.y) * t))
                }
                path.addLine(to: CGPoint(x: bottom.x, y: 400))
                path.addLine(to: CGPoint(x: 400, y: 400))
                path.addLine(to: CGPoint(x: 400, y: 0))
                path.closeSubpath()
            }
        }

        func draw(in canvas: GraphicsContext, index: Double, time: Double) {
            let frame = CGRect(x: 0, y: 0, width: 400, height: 400)
            let spring = unit((time - 0.075) / 0.55)
            let recoil =
                7 * (ease((time + 0.05) / 0.125) - ease((time - 0.09) / 0.46))
                - 18 * sin(.pi * spring * 2.15) * (1 - spring) * (1 - spring)
            var layer = canvas
            layer.translateBy(x: 200 + recoil, y: 200 + (index - 1) * 10)
            layer.rotate(by: .radians((index - 1) * 0.034 + 0.023 * sin(spring * .pi * 2) * (1 - spring)))
            layer.translateBy(x: -200, y: -200)
            guard time > 0 else {
                layer.draw(image, in: frame)
                return
            }
            var body = layer
            body.clip(to: stub, options: .inverse)
            body.draw(image, in: frame)
            guard time < 0.631 else { return }
            let flight = unit((time - 0.091) / 0.611)
            let x = flight * (240 - index * 24)
            let y = flight * (-178 - index * 43) + flight * flight * 215
            let spin = ease(time / 0.175) * 0.26 + flight * (0.78 + index * 0.21)
            layer.opacity = 1 - ease((time - 0.355) / 0.276)
            layer.translateBy(x: pivot.x + x, y: pivot.y + y)
            layer.rotate(by: .radians(spin))
            layer.scaleBy(x: 1 - 0.16 * flight, y: 1 - 0.16 * flight)
            layer.translateBy(x: -pivot.x, y: -pivot.y)
            layer.clip(to: stub)
            layer.draw(image, in: frame)
        }
    }
}

private func unit(_ value: Double) -> Double { max(0, min(1, value)) }

private func ease(_ value: Double) -> Double {
    let t = unit(value)
    return t * t * (3 - 2 * t)
}
