import SwiftUI

/// A small moving example of a style, drawn from the user's photos: the style cards, and the screen while a film is made.
struct StylePreview {
    struct Shot { let picture: Photo; let also: [Photo]; let start: Double; let length: Double }
    let style: String?
    let shots: [Shot]
    var seconds: Double { shots.last.map { $0.start + $0.length } ?? 0 }

    /// `photos` one after another, `count` shots of the style's own length, or stretched over `seconds`.
    init(style: String?, photos: [Photo], count: Int, seconds: Double? = nil) {
        let bases: [String: Double] = ["CINEMA": 2.4, "DRIVE": 0.6, "ROMANCE": 3, "STORY": 2.6, "CELEBRATION": 1.3]
        let base = bases[style ?? "CINEMA"] ?? 2.4
        let beat: [Double] = style == "DRIVE" ? [1, 1, 2, 1, 0.5, 0.5, 1, 1] : [1, 0.8, 1.2]
        let lengths = (0..<count).map { base * beat[$0 % beat.count] }, scale = seconds.map { $0 / lengths.reduce(0, +) } ?? 1
        var start = 0.0
        shots = photos.isEmpty ? [] : lengths.enumerated().map { i, length in
            let at = i * photos.count / count
            defer { start += length * scale }
            return Shot(picture: photos[at], also: [photos[(at + 1) % photos.count], photos[(at + 2) % photos.count]], start: start, length: length * scale)
        }
        self.style = style
    }

    /// The previews of the style cards: each starts from other photos, wide ones when there are enough.
    static func card(_ style: String, photos: [Photo]) -> StylePreview {
        let wide = photos.filter { $0.aspect > 1.2 }, source = wide.count > 5 ? wide : photos
        guard !source.isEmpty else { return .init(style: style, photos: [], count: 6) }
        let first = (["DRIVE": 3, "ROMANCE": 7, "STORY": 5, "CELEBRATION": 9][style] ?? 0) % source.count
        return .init(style: style, photos: Array((source[first...] + source).prefix(8)), count: 6)
    }

    func draw(_ context: GraphicsContext, _ size: CGSize, at time: Double) {
        guard let i = shots.firstIndex(where: { time < $0.start + $0.length }) ?? shots.indices.last else { return }
        let shot = shots[i], next = shots.indices.contains(i + 1) ? shots[i + 1] : nil
        let past = time - shot.start, p = clamp(past / shot.length), side = i.isMultiple(of: 2) ? 1.0 : -1.0, full = CGRect(origin: .zero, size: size)
        func fill(_ color: Color, _ opacity: Double = 1) { context.fill(Path(full), with: .color(color.opacity(opacity))) }
        func over(_ opacity: Double, _ draw: (GraphicsContext) -> Void) { var layer = context; layer.opacity = opacity; draw(layer) }
        switch style {
        case "DRIVE":
            let e = out(past / 0.28)
            picture(context, shot.picture, size, 1.34 - e * 0.26 + p * 0.03, side * (1 - e) * 1.6)
            fill(.white, 0.32 * (1 - out(past / 0.12)))
        case "ROMANCE":
            picture(context, shot.picture, size, 1.02 + p * 0.09)
            if let next { let q = clamp((past - shot.length * 0.62) / (shot.length * 0.38)); over(q * q * (3 - 2 * q)) { picture($0, next.picture, size, 1.02) } }
            fill(Theme.romance, 0.13)
        case "CELEBRATION":
            func zoom(_ p: Double) -> Double { 1.04 + p * 0.16 }
            guard p >= 0.5 else { return picture(context, shot.picture, size, zoom(p / 0.5)) }
            // The snap: the picture stops as a print.
            let q = out((past - shot.length * 0.5) / 0.22), scale = 1 - q * 0.22, edge = size.height * 0.02
            picture(context, shot.picture, size, zoom(1))
            fill(.black, 0.25)
            var print = context
            print.translateBy(x: size.width / 2, y: size.height / 2)
            print.rotate(by: .radians(side * q * 0.035))
            print.scaleBy(x: scale, y: scale)
            print.translateBy(x: -size.width / 2, y: -size.height / 2)
            print.fill(Path(full.insetBy(dx: -edge / scale, dy: -edge / scale)), with: .color(.white))
            print.clip(to: Path(full))
            picture(print, shot.picture, size, zoom(1))
            fill(.white, 0.9 * (1 - q))
        case "STORY":
            fill(Theme.story)
            let (w, h) = (size.width, size.height), g = h * 0.035, big = (w - g * 3) * 0.62, small = w - g * 3 - big, half = (h - g * 3) / 2
            let (a, b, c) = (out(p * 3.2), out(p * 3.2 - 0.45), out(p * 3.2 - 0.9)), left = side > 0
            let x = left ? g : g * 2 + small, sx = left ? g * 2 + big : g
            cover(context, shot.picture.picture, CGRect(x: x, y: g + (1 - a) * h, width: big, height: h - g * 2), 1.04 + p * 0.05)
            cover(context, shot.also[0].picture, CGRect(x: sx + (1 - b) * w * side * 0.5, y: g, width: small, height: half), 1.04 + p * 0.04)
            cover(context, shot.also[1].picture, CGRect(x: sx, y: g * 2 + half + (1 - c) * h * 0.7, width: small, height: half), 1.08 - p * 0.04)
        default:
            picture(context, shot.picture, size, side > 0 ? 1.03 + p * 0.1 : 1.13 - p * 0.1, side * (p - 0.5) * 0.8)
            if let next { over(clamp((past - shot.length + 0.22) / 0.22)) { picture($0, next.picture, size, side < 0 ? 1.03 : 1.13, side * 0.4) } }
        }
    }

    /// A wide photo fills the frame, a tall one stands on its own blurred colours.
    private func picture(_ context: GraphicsContext, _ photo: Photo, _ size: CGSize, _ zoom: Double, _ dx: Double = 0) {
        let full = CGRect(origin: .zero, size: size)
        if photo.aspect >= 1.2 { return cover(context, photo.picture, full, zoom, dx) }
        cover(context, photo.soft, full, 1.15)
        context.fill(Path(full), with: .color(.black.opacity(0.18)))
        let height = size.height * zoom, width = height * photo.aspect
        var layer = context
        layer.clip(to: Path(full))
        layer.draw(Image(decorative: photo.picture, scale: 1), in: CGRect(x: (size.width - width) / 2 + dx * size.width * 0.04, y: (size.height - height) / 2, width: width, height: height))
    }
    private func cover(_ context: GraphicsContext, _ image: CGImage, _ box: CGRect, _ zoom: Double, _ dx: Double = 0) {
        let scale = max(box.width / Double(image.width), box.height / Double(image.height)) * zoom
        let width = Double(image.width) * scale, height = Double(image.height) * scale
        var layer = context
        layer.clip(to: Path(box))
        layer.draw(Image(decorative: image, scale: 1), in: CGRect(x: box.minX + (box.width - width) / 2 + dx * (width - box.width) / 2, y: box.minY + (box.height - height) / 2, width: width, height: height))
    }
    private func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
    private func out(_ p: Double) -> Double { 1 - pow(1 - clamp(p), 3) }
}

/// The style cards under the chat with Create.
struct StylePicker: View {
    let store: MovieStore
    let narrow: Bool
    @State private var hovered: Style?
    @State private var began = Date.now
    @State private var previews: [String: StylePreview] = [:]
    @Environment(\.accessibilityReduceMotion) private var calm

    var body: some View {
        VStack(spacing: 10) {
            if narrow {
                ScrollView(.horizontal) { HStack(spacing: Theme.gap) { ForEach(Style.all) { card($0).frame(width: 104, height: 65) } }.padding(3) }.scrollIndicators(.never)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(spacing: Theme.gap), count: 3), spacing: Theme.gap) { ForEach(Style.all) { card($0).aspectRatio(4 / 3, contentMode: .fit) } }
            }
            HStack(spacing: 6) {
                Text(verbatim: (hovered ?? store.style).hint).font(Theme.small).foregroundStyle(Theme.dim).lineLimit(2)
                Spacer(minLength: 0)
                Button("Create") { store.create() }.buttonStyle(BigStyle(height: 40, padding: 18, font: Theme.strong))
            }
        }
        .padding(Theme.boxGap)
        .background(Theme.picker, in: .rect(cornerRadius: Theme.Radius.box))
        .padding(EdgeInsets(top: 4, leading: Theme.boxGap, bottom: 0, trailing: Theme.boxGap))
        .onAppear(perform: refresh)
        .onChange(of: store.photos.count) { refresh() }
    }

    private func refresh() {
        previews = Dictionary(uniqueKeysWithValues: Style.all.compactMap(\.id).map { ($0, StylePreview.card($0, photos: store.photos)) })
    }

    private func card(_ style: Style) -> some View {
        // Taken out of the state here: a Canvas does not notice a change by itself.
        let plays = (hovered ?? store.style) == style && !calm, chosen = store.style == style, films = previews, began = began
        return Button { store.style = style; self.began = .now } label: {
            TimelineView(.animation(paused: !plays)) { context in
                Canvas { canvas, size in draw(style, films, canvas, size, plays ? context.date.timeIntervalSince(began) : nil) }
            }
            .background(Theme.screen)
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: style.title).font(Theme.badge).padding(EdgeInsets(top: 18, leading: 8, bottom: 5, trailing: 6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(.rect(cornerRadius: Theme.Radius.card))
            .overlay { RoundedRectangle(cornerRadius: Theme.Radius.card + (chosen ? 3 : 1)).strokeBorder(chosen ? .white : Theme.line, lineWidth: chosen ? 3 : 1).padding(chosen ? -3 : -1) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .scaleEffect(hovered == style ? 1.05 : 1)
        .zIndex(hovered == style ? 1 : 0)
        .animation(Theme.touch, value: hovered)
        .onHover { over in if over { hovered = style; self.began = .now } else if hovered == style { hovered = nil } }
        .help(Text(verbatim: style.hint))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// `time` nil: the still of a card that does not play. Auto goes through all the styles.
    private func draw(_ style: Style, _ previews: [String: StylePreview], _ context: GraphicsContext, _ size: CGSize, _ time: Double?) {
        if let id = style.id {
            guard let film = previews[id], film.seconds > 0 else { return }
            let still = id == "CELEBRATION" ? film.shots[0].length * 0.8 : 0.9
            return film.draw(context, size, at: (time ?? still).truncatingRemainder(dividingBy: film.seconds))
        }
        let time = max(0, time ?? 0.5), order = ["CINEMA", "DRIVE", "ROMANCE", "STORY", "CELEBRATION"], part = time.truncatingRemainder(dividingBy: 1.5)
        previews[order[Int(time / 1.5) % order.count]]?.draw(context, size, at: 0.1 + part)
        let q = 1 - pow(1 - min(1, part / 0.3), 3)
        if time > 1.5, q < 1 { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.screen.opacity((1 - q) * 0.8))) }
    }
}
