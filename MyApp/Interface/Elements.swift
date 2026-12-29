import SwiftUI

/// Elements more than one screen uses.

/// The pill with a hair line: Add, New movie, Stop, Photos, Share.
struct PillStyle: ButtonStyle {
    var height = 36.0
    var padding = 14.0
    @Environment(\.isEnabled) private var enabled
    @State private var over = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.text)
            .padding(.horizontal, padding)
            .frame(height: height)
            .background(.white.opacity(over ? 0.2 : 0.1), in: .capsule)
            .overlay(Capsule().strokeBorder(Theme.line))
            .contentShape(.capsule)
            .opacity(enabled ? 1 : 0.5)
            .animation(Theme.hover, value: over)
            .onHover { over = $0 }
    }
}

/// The white button of a screen.
struct BigStyle: ButtonStyle {
    var height = 48.0
    var padding = 26.0
    var font = Theme.button
    /// The quiet look of Pause.
    var soft = false
    @Environment(\.isEnabled) private var enabled
    @State private var over = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(soft ? Theme.ink : Theme.onPaper)
            .padding(.horizontal, padding)
            .frame(height: height)
            .background(.white.opacity(soft ? 0.14 : 1), in: .capsule)
            .contentShape(.capsule)
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : over && enabled ? 1.04 : 1)
            .animation(Theme.press, value: over)
            .animation(Theme.press, value: configuration.isPressed)
            .onHover { over = $0 }
    }
}

/// The outlined chip of the chat: Style, Music and the suggestions.
struct ChipStyle: ButtonStyle {
    var on = false
    var hot = false
    @State private var over = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.small)
            .foregroundStyle(hot ? Theme.onHot : Theme.ink)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background(hot ? Theme.hot : .white.opacity(on ? 0.2 : over ? 0.16 : 0), in: .capsule)
            .overlay(Capsule().strokeBorder(.white.opacity(0.3)))
            .contentShape(.capsule)
            .scaleEffect(hot ? 1.08 : 1)
            .animation(Theme.touch, value: hot)
            .animation(Theme.hover, value: over)
            .onHover { over = $0 }
    }
}

/// Three bars that dance while something goes on. Layers of their own: the window is not laid out again for them.
struct Bars: NSViewRepresentable {
    let busy: Bool
    @Environment(\.accessibilityReduceMotion) private var calm

    final class Host: NSView {
        let bars = (0..<3).map { _ in CALayer() }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for (i, bar) in bars.enumerated() {
                bar.frame = CGRect(x: Double(i) * 6, y: 0, width: 3, height: 14)
                bar.cornerRadius = 1.5
                layer?.addSublayer(bar)
            }
        }
        required init?(coder: NSCoder) { nil }
        override var intrinsicContentSize: NSSize { NSSize(width: 15, height: 14) }
    }
    func makeNSView(context: Context) -> Host { Host() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Host, context: Context) -> CGSize? { CGSize(width: 15, height: 14) }
    func updateNSView(_ view: Host, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in view.bars.enumerated() {
            bar.backgroundColor = NSColor(busy ? Theme.hot : .white.opacity(0.75)).cgColor
            bar.bounds.size.height = busy ? 14 : 4
            if busy, !calm {
                guard bar.animation(forKey: "dance") == nil else { continue }
                let dance = CABasicAnimation(keyPath: "transform.scale.y")
                dance.fromValue = 0.25; dance.toValue = 1; dance.duration = 0.7; dance.autoreverses = true; dance.repeatCount = .infinity
                dance.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dance.timeOffset = [0, 0.35, 0.6][i]
                dance.isRemovedOnCompletion = false
                bar.add(dance, forKey: "dance")
            } else { bar.removeAllAnimations() }
        }
        CATransaction.commit()
    }
}

/// Five cards fanned out, over the words of the empty and the setup screen.
struct Fan: View {
    enum Spread { case rest, hover, drop }
    var card: Double
    var spread = Spread.rest
    /// Photos that are not dimmed, from the left.
    var lit = 5
    var body: some View {
        ZStack {
            ForEach(-2..<3) { i in
                let n = Double(i), step = spread == .drop ? 0.74 : spread == .hover ? 0.52 : 0.46
                let drop = spread == .drop ? n * n * 0.06 - 0.08 : spread == .hover ? n * n * 0.04 - 0.03 : n * n * 0.04
                Image("Fan\(i + 3)")
                    .resizable().scaledToFill()
                    .opacity(i + 2 < lit ? 1 : 0.16).animation(Theme.light, value: lit)
                    .frame(width: card * 0.8, height: card)
                    .background(Theme.emptyCard)
                    .clipShape(.rect(cornerRadius: Theme.Radius.card))
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.card + 4).fill(.white).padding(-4))
                    .shadow(color: .black.opacity(0.45), radius: 17, y: 14)
                    .rotationEffect(.degrees(n * (spread == .drop ? 12 : spread == .hover ? 8 : 7)))
                    .scaleEffect(spread == .drop ? 1.06 : 1)
                    .offset(x: n * step * card * 0.8, y: drop * card)
            }
        }
        .animation(Theme.move, value: spread)
        .accessibilityHidden(true)
    }
}

/// Children in lines, each as wide as it wants.
struct Flow: Layout {
    var spacing = 6.0
    private func places(_ width: Double, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], x = 0.0, y = 0.0, line = 0.0, widest = 0.0
        for view in subviews {
            let size = view.sizeThatFits(.init(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        return (points, CGSize(width: widest, height: y + line))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { places(proposal.width ?? .infinity, subviews).size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, places(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .init(width: bounds.width, height: nil))
        }
    }
}

/// Lines of the mockup's icons, drawn in a square of `size` units.
struct Icon: View {
    enum Name { case plus, film, cross, send, style, music, play, pause, bin, grid, share }
    let name: Name
    var size = 14.0
    var body: some View {
        Canvas { context, canvas in
            context.scaleBy(x: canvas.width / box, y: canvas.height / box)
            if name == .play || name == .pause { context.fill(path, with: .foreground) }
            else { context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: name == .send ? 2.2 : 1.6, lineCap: .round, lineJoin: .round)) }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
    private var box: Double { switch name { case .cross: 10; case .send, .style, .music: 16; case .play, .pause: 18; default: 14 } }
    private var path: Path {
        Path { p in
            func line(_ points: (Double, Double)...) { p.addLines(points.map { CGPoint(x: $0.0, y: $0.1) }) }
            func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) { p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerSize: CGSize(width: r, height: r)) }
            func dot(_ x: Double, _ y: Double, _ r: Double) { p.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)) }
            switch name {
            case .plus: line((7, 1.5), (7, 12.5)); line((1.5, 7), (12.5, 7))
            case .film: box(1, 2.5, 12, 9, 2); line((5.8, 5.2), (5.8, 8.8), (9, 7)); p.closeSubpath()
            case .cross: line((2, 2), (8, 8)); line((8, 2), (2, 8))
            case .send: line((8, 13.5), (8, 3)); line((3.5, 7.5), (8, 3), (12.5, 7.5))
            case .style: box(1.5, 2.5, 13, 11, 2.5); line((6.5, 5.8), (6.5, 10.2), (10, 8)); p.closeSubpath()
            case .music: line((6, 12.5), (6, 3), (13, 1.5), (13, 11)); dot(4, 12.5, 2); dot(11, 11, 2)
            case .play: line((4, 2), (16, 9), (4, 16)); p.closeSubpath()
            case .pause: p.addRect(CGRect(x: 3, y: 2, width: 4, height: 14)); p.addRect(CGRect(x: 11, y: 2, width: 4, height: 14))
            case .bin: line((1.5, 3.5), (12.5, 3.5)); line((5, 3.5), (5, 1.5), (9, 1.5), (9, 3.5)); line((3, 3.5), (3.7, 12.5), (10.3, 12.5), (11, 3.5))
            case .grid: for x in [1.5, 8] { for y in [1.5, 8] { box(x, y, 4.5, 4.5, 1) } }
            case .share: line((7, 9), (7, 1.5)); line((4.2, 4), (7, 1.3), (9.8, 4)); line((3.5, 6.5), (2, 6.5), (2, 13), (12, 13), (12, 6.5), (10.5, 6.5))
            }
        }
    }
}

/// Where the tiles and the strip are in the window, for photos that fly between them.
final class Frames {
    var tiles: [Photo.ID: CGRect] = [:]
    var grid = CGRect.zero
    var strip = CGRect.zero
}
extension EnvironmentValues { @Entry var frames = Frames() }

extension View {
    /// A picture of the window's own coordinate space.
    func frame(in frames: Frames, _ keep: @escaping (Frames, CGRect) -> Void) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .named("window")) } action: { keep(frames, $0) }
    }
}
