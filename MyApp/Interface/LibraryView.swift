import SwiftUI

/// The photos in even lines. They light up as they are looked through; the chosen ones stay lit when a film is made.
struct LibraryView: View {
    let store: MovieStore
    let height: Double
    let look: (Photo) -> Void
    @Environment(\.frames) private var frames
    var body: some View {
        ScrollView {
            JustifiedLines(height: height, gap: Theme.gap) {
                ForEach(store.photos) { photo in
                    PhotoTile(photo: photo, drop: store.dropPoint, look: { look(photo) }, remove: { withAnimation(Theme.shift) { store.remove(photo) } })
                        .layoutValue(key: JustifiedLines.Aspect.self, value: photo.aspect)
                        .transition(.opacity)
                }
            }
            .padding(Theme.gridPadding)
            .animation(Theme.shift, value: store.photos.map(\.id))
        }
        .scrollIndicators(.never)
        .frame(in: frames) { $0.grid = $1 }
        .overlay(alignment: .bottomTrailing) {
            // The same place as on the next screen: Gemma thinks here for a while.
            if store.screen == .picking {
                Button("Stop") { store.stop() }.buttonStyle(PillStyle(height: Theme.action, padding: 18)).background(Theme.cross, in: .capsule)
                    .padding(.trailing, Theme.moviePadding.trailing).padding(.bottom, Theme.moviePadding.bottom).transition(.opacity)
            }
        }
    }
}

struct PhotoTile: View {
    let photo: Photo
    let drop: CGPoint?
    let look: () -> Void
    let remove: () -> Void
    @State private var over = false
    @State private var lands = false
    @Environment(\.frames) private var frames
    @Environment(\.accessibilityReduceMotion) private var calm

    var body: some View {
        tile
            .frame(in: frames) { $0.tiles[photo.id] = $1 }
            .modifier(Landing(from: drop, place: photo.place, lands: lands, waits: !photo.arrived && !calm))
            .onAppear { if !photo.arrived { photo.arrived = true; lands = true } }
    }

    private var tile: some View {
        Button(action: look) {
            Color.clear.overlay {
                Image(decorative: photo.picture, scale: 1).resizable().scaledToFill().scaleEffect(over ? 1.06 : 1).animation(Theme.zoom, value: over)
            }
            .overlay { Theme.shade.opacity(shade).animation(photo.mark == .now ? Theme.glance : Theme.look, value: shade) }
            .overlay { if !calm { Sweep(on: photo.mark != .waiting) } }
            .overlay(alignment: .bottomLeading) {
                if let length = photo.length {
                    HStack(spacing: 4) { Icon(name: .play, size: 10); Text(verbatim: length).font(Theme.badge) }
                        .shadow(color: .black, radius: 2, y: 1).padding(EdgeInsets(top: 0, leading: 8, bottom: 7, trailing: 0))
                }
            }
            .background(Theme.tile)
            .clipShape(.rect(cornerRadius: Theme.Radius.tile))
            .contentShape(.rect(cornerRadius: Theme.Radius.tile))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(photo.length == nil ? Text("View photo") : Text("View video"))
        .accessibilityAction(named: Text("Remove"), remove)
        .overlay { if photo.chosen == true { RoundedRectangle(cornerRadius: Theme.Radius.tile + 3).strokeBorder(.white, lineWidth: 3).padding(-3) } }
        .overlay(alignment: .topTrailing) {
            Button(action: remove) { Icon(name: .cross, size: 10).frame(width: 28, height: 28).background(Theme.cross, in: .circle) }
                .buttonStyle(.plain).padding(6).opacity(over ? 1 : 0).animation(Theme.hover, value: over)
                .accessibilityLabel(Text("Remove"))
        }
        .onHover { over = $0 }
    }

    private var shade: Double {
        if let chosen = photo.chosen { return chosen ? 0 : 0.86 }
        return switch photo.mark { case .waiting: 0.68; case .now: 0.2; case .seen: 0 }
    }
}

/// A band of light that crosses the photo once when it is looked at.
private struct Sweep: View {
    let on: Bool
    var body: some View {
        GeometryReader { box in
            LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: .white.opacity(0.55), location: 0.5), .init(color: .clear, location: 0.7)],
                           startPoint: UnitPoint(x: 0, y: 0.45), endPoint: UnitPoint(x: 1, y: 0.55))
                .offset(x: box.size.width * (on ? 1.1 : -1.1))
                .animation(Theme.sweep, value: on)
        }
        .allowsHitTesting(false)
    }
}

/// Dropped photos burst out of the cursor and settle in their places.
private struct Landing: ViewModifier {
    struct Flight { var ring = 0.0, home = 0.0, opacity = 0.0 }
    let from: CGPoint?
    let place: Int
    let lands: Bool
    @State var waits: Bool
    func body(content: Content) -> some View {
        if waits {
            content.keyframeAnimator(initialValue: Flight(), trigger: lands) { view, flight in
                view.visualEffect { [from, place] view, box in
                    let frame = box.frame(in: .named("window")), window = box.bounds(of: .named("window")) ?? .zero
                    let start = from ?? CGPoint(x: window.width / 2, y: window.height / 2)
                    let angle = (Double(place) * 2.4).truncatingRemainder(dividingBy: 6.28), radius = 60 + Double(place % 5) * 26
                    let small = min(0.5, 90 / max(1, frame.width)), away = 1 - flight.home
                    return view
                        .scaleEffect((0.05 + (small - 0.05) * flight.ring) * away + flight.home)
                        .rotationEffect(.degrees(Double(place % 7 - 3) * 6 * flight.ring * away))
                        .offset(x: (start.x + cos(angle) * radius * flight.ring - frame.midX) * away, y: (start.y + sin(angle) * radius * flight.ring - frame.midY) * away)
                        .opacity(flight.opacity)
                }
            } keyframes: { _ in
                let wait = Double(min(place, 40)) * 0.022 + 0.001
                KeyframeTrack(\.ring) {
                    LinearKeyframe(0, duration: wait)
                    LinearKeyframe(1, duration: 0.4, timingCurve: .bezier(startControlPoint: .init(x: 0.2, y: 0.85), endControlPoint: .init(x: 0.25, y: 1)))
                }
                KeyframeTrack(\.home) {
                    LinearKeyframe(0, duration: wait + 0.4)
                    LinearKeyframe(1, duration: 0.65, timingCurve: .bezier(startControlPoint: .init(x: 0.5, y: 0), endControlPoint: .init(x: 0.15, y: 1)))
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: wait)
                    LinearKeyframe(1, duration: 0.4)
                }
            }
        } else { content }
    }
}

/// Lines of one height filled to the edge; a picture grows by at most 1.45, the last line keeps its own widths.
struct JustifiedLines: Layout {
    struct Aspect: LayoutValueKey { static let defaultValue = 1.5 }
    let height: Double
    let gap: Double

    private func frames(_ width: Double, _ subviews: Subviews) -> [CGRect] {
        var result: [CGRect] = [], line: [Double] = [], y = 0.0
        func close(last: Bool) {
            let own = line.reduce(0, +), room = width - gap * Double(line.count - 1), scale = last ? min(1, room / own) : min(1.45, room / own)
            var x = 0.0
            for item in line { result.append(CGRect(x: x, y: y, width: item * scale, height: height)); x += item * scale + gap }
            y += height + gap
            line = []
        }
        for view in subviews {
            let item = view[Aspect.self] * height
            if !line.isEmpty, line.reduce(0, +) + item + gap * Double(line.count) > width { close(last: false) }
            line.append(item)
        }
        if !line.isEmpty { close(last: true) }
        return result
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 800
        return CGSize(width: width, height: frames(width, subviews).last?.maxY ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }
}

/// One photo over the whole window; a click or Escape closes it.
struct PhotoViewer: View {
    let photo: Photo
    let store: MovieStore
    let close: () -> Void
    @State private var large: CGImage?
    @State private var open = false
    @Environment(\.frames) private var frames
    var body: some View {
        GeometryReader { window in
            let room = CGSize(width: window.size.width - 56, height: window.size.height - 56)
            let scale = min(room.width / photo.aspect, room.height), width = scale * photo.aspect
            let tile = frames.tiles[photo.id] ?? CGRect(x: window.size.width / 2, y: window.size.height / 2, width: 1, height: 1)
            Theme.viewer
            Image(decorative: large ?? photo.picture, scale: 1).resizable()
                .frame(width: width, height: scale)
                .clipShape(.rect(cornerRadius: Theme.Radius.card))
                .scaleEffect(open ? 1 : tile.width / width)
                .position(open ? CGPoint(x: window.size.width / 2, y: window.size.height / 2) : CGPoint(x: tile.midX, y: tile.midY))
            Button(action: close) { Icon(name: .cross, size: 14).frame(width: 44, height: 44).background(.white.opacity(0.18), in: .circle) }
                .buttonStyle(.plain).accessibilityLabel(Text("Close"))
                .position(x: window.size.width - 40, y: 40)
        }
        .contentShape(.rect)
        .onTapGesture(perform: close)
        .onAppear { withAnimation(Theme.bubble) { open = true } }
        .task { large = await store.large(photo) }
    }
}
