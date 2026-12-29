import SwiftUI

/// The film: while it is made the strip fills with its photos; when it is done it plays, with the strip as its timeline.
struct MovieView: View {
    let store: MovieStore
    let player: MoviePlayer
    let size: CGSize
    /// Photos that have reached the strip.
    let landed: Int
    let narrow: Bool
    @State private var wasPlaying: Bool?
    @State private var sync: Date?
    @Environment(\.accessibilityReduceMotion) private var calm

    private var done: Bool { store.screen == .done }
    private var cut: Movie.Cut? { store.movie?.cut }

    var body: some View {
        VStack(spacing: narrow ? Theme.gap : Theme.movieGap) {
            screen
            reel.frame(maxWidth: Theme.content)
            actions.frame(maxWidth: Theme.content)
        }
        .padding(narrow ? Theme.moviePaddingNarrow : Theme.moviePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Theme.grow, value: done)
        .onChange(of: store.syncing) { _, on in sync = on ? .now : nil }
        .onChange(of: store.movie?.cut.revision) { old, _ in
            guard let cut, done else { return }
            // Remove shot and Undo stay where they were; another film starts from its beginning.
            if let shown, shown === store.movie { player.load(cut, at: cut.shots[min(place, cut.shots.count - 1)].start + 0.01, plays: false) }
        }
        .onChange(of: store.screen, initial: true) { show() }
        .onChange(of: store.movie?.id) { show() }
    }

    @State private var shown: Movie?
    @State private var place = 0
    private func show() {
        guard done, let film = store.movie else { shown = nil; return player.play(false) }
        guard shown !== film else { return }
        shown = film
        player.load(film.cut, at: calm ? 0.5 : 0, plays: !calm)
    }

    // MARK: Screen

    private var screenSize: CGSize {
        let side = narrow ? 48.0 : 80, around = narrow ? 172.0 : done ? 194 : 208
        let width = max(120, min(size.width - side, (size.height - around) * 16 / 9, done || narrow ? .infinity : 720))
        return CGSize(width: width, height: width * 9 / 16)
    }

    private var screen: some View {
        ZStack {
            Theme.screen
            if done { PlayerView(player: player.player) } else { making }
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .clipShape(.rect(cornerRadius: Theme.Radius.screen))
        .contentShape(.rect(cornerRadius: Theme.Radius.screen))
        .shadow(color: .black.opacity(0.5), radius: 30, y: 20)
        .onTapGesture { if done { player.play(!player.isPlaying) } }
        .modifier(DragOut(url: done ? cut?.url : nil, poster: cut?.poster))
        .accessibilityLabel(Text("Movie"))
    }

    /// The photo that has just landed; then a run through all of them while the film is cut to the music.
    @ViewBuilder private var making: some View {
        if !store.picked.isEmpty {
            let film = StylePreview(style: store.pickedStyle, photos: store.picked, count: store.picked.count, seconds: Self.syncSeconds)
            TimelineView(.animation(paused: sync == nil || calm)) { context in
                Canvas { canvas, size in
                    if let sync { film.draw(canvas, size, at: min(film.seconds - 0.01, max(0, context.date.timeIntervalSince(sync)))) }
                    else if landed > 0, film.shots.indices.contains(landed - 1) { film.draw(canvas, size, at: film.shots[landed - 1].start + film.shots[landed - 1].length * 0.55) }
                }
            }
        }
    }
    private static let syncSeconds = 9.0

    // MARK: Strip

    private var reel: some View {
        GeometryReader { box in
            let position = done ? player.position / max(0.1, cut?.seconds ?? 1) : 0
            VStack(spacing: 4) {
                strip(box.size.width)
                Wave(on: done || store.syncing)
            }
            .overlay(alignment: .topLeading) {
                Capsule().fill(Theme.hot).frame(width: 3, height: Theme.strip + 4 + Theme.wave + 7)
                    .offset(x: box.size.width * (done ? position : store.syncing ? 1 : 0) - 1, y: -5)
                    .animation(done ? nil : Theme.steady(Self.syncSeconds), value: store.syncing)
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard done, let cut else { return }
                    if wasPlaying == nil { wasPlaying = player.isPlaying; player.play(false) }
                    player.seek(drag.location.x / box.size.width * cut.seconds)
                }
                .onEnded { _ in if wasPlaying == true { player.play(true) }; wasPlaying = nil })
        }
        .frame(height: Theme.strip + 4 + Theme.wave)
        .accessibilityElement()
        .accessibilityLabel(Text("Playhead"))
        .accessibilityValue(Text(verbatim: Movie.clock(player.position)))
        .accessibilityAdjustableAction { player.seek(player.position + ($0 == .increment ? 1 : -1)) }
    }

    private var current: Int { cut?.shots.lastIndex { $0.start <= player.position + 0.001 } ?? 0 }

    private func strip(_ width: Double) -> some View {
        let shots = done ? cut?.shots ?? [] : []
        let count = done ? shots.count : store.picked.count, room = width - 2 * Double(max(0, count - 1))
        let whole = shots.enumerated().reduce(0.0) { $0 + ($1.offset == store.removing ? 0 : $1.element.length) }
        return HStack(spacing: 2) {
            if done {
                ForEach(Array(shots.enumerated()), id: \.element.id) { i, shot in
                    slot(shot.picture, on: i == current).frame(width: i == store.removing ? 0 : room * shot.length / max(0.1, whole)).opacity(i == store.removing ? 0 : 1)
                }
            } else {
                ForEach(Array(store.picked.enumerated()), id: \.offset) { i, photo in
                    slot(photo.picture, on: false).frame(width: room / Double(max(1, count))).opacity(i < landed ? 1 : 0)
                }
            }
        }
        .frame(width: width, height: Theme.strip, alignment: .leading)
        .background(.white.opacity(0.07))
        .clipShape(.rect(cornerRadius: Theme.Radius.strip))
        .animation(Theme.collapse, value: store.removing)
        .modifier(StripFrame())
    }

    private func slot(_ picture: CGImage?, on: Bool) -> some View {
        Color.clear
            .overlay { if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: Theme.Radius.slot))
            .overlay { if on { RoundedRectangle(cornerRadius: Theme.Radius.slot).strokeBorder(.white, lineWidth: 3) } }
    }

    // MARK: Buttons

    private var words: Bool { size.width > 640 }

    private var actions: some View {
        HStack(spacing: narrow ? 6 : 10) {
            if done {
                Button { player.play(!player.isPlaying) } label: {
                    Icon(name: player.isPlaying ? .pause : .play, size: 18).frame(width: 48, height: 48).background(.white.opacity(0.14), in: .circle).contentShape(.circle)
                }
                .buttonStyle(.plain).accessibilityLabel(player.isPlaying ? Text("Pause") : Text("Play"))
                if size.width > 460 {
                    Text(verbatim: "\(Movie.clock(player.position)) / \(Movie.clock(cut?.seconds ?? 0))").monospacedDigit().foregroundStyle(Theme.dim).lineLimit(1).fixedSize()
                }
                Spacer(minLength: 0)
                pill("Remove shot", .bin) { place = current; player.play(false); store.removeShot(current) }.disabled(store.isBusy)
                pill("Photos", .grid) { withAnimation(Theme.fade) { store.toLibrary() } }.disabled(store.isBusy)
                if let url = cut?.url {
                    ShareLink(item: MovieFile(url: url), preview: SharePreview(Text(verbatim: MovieFile.name), image: Image(decorative: cut?.poster ?? Self.blank, scale: 1))) { label("Share", .share) }
                        .buttonStyle(PillStyle(height: Theme.action, padding: 18))
                }
                Button("Save") { SavePanel.run(store) }.buttonStyle(BigStyle(height: Theme.action))
            } else {
                Text(verbatim: Style.title(store.pickedStyle)).foregroundStyle(Theme.dim)
                Spacer(minLength: 0)
                Button("Stop") { store.stop() }.buttonStyle(PillStyle(height: Theme.action, padding: 18))
            }
        }
        .frame(height: 48)
    }
    private static let blank = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!

    private func pill(_ title: LocalizedStringKey, _ icon: Icon.Name, action: @escaping () -> Void) -> some View {
        Button(action: action) { label(title, icon) }.buttonStyle(PillStyle(height: Theme.action, padding: narrow ? 14 : 18))
    }
    private func label(_ title: LocalizedStringKey, _ icon: Icon.Name) -> some View {
        HStack(spacing: 7) { Icon(name: icon); if words { Text(title).lineLimit(1).fixedSize() } }.accessibilityElement(children: .ignore).accessibilityLabel(Text(title))
    }
}

private struct StripFrame: ViewModifier {
    @Environment(\.frames) private var frames
    func body(content: Content) -> some View { content.frame(in: frames) { $0.strip = $1 } }
}

/// The film leaves the window as a file under the cursor.
private struct DragOut: ViewModifier {
    let url: URL?
    let poster: CGImage?
    func body(content: Content) -> some View {
        if let url {
            content.draggable(MovieFile(url: url)) {
                if let poster {
                    Image(decorative: poster, scale: 1).resizable().scaledToFill().frame(width: 190, height: 107).clipShape(.rect(cornerRadius: Theme.Radius.card))
                        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.card).strokeBorder(.white, lineWidth: 3) }
                }
            }
        } else { content }
    }
}

/// 120 bars under the strip that rise from left to right with the music.
private struct Wave: View {
    let on: Bool
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<120, id: \.self) { i in
                let n = Double(i), part = (22 + 60 * abs(sin(n * 0.37) * cos(n * 0.11)) + (i.isMultiple(of: 8) ? 18 : 0)) / 100
                Capsule().fill(.white.opacity(0.5)).frame(maxWidth: .infinity).frame(height: Theme.wave * part)
                    .scaleEffect(y: on ? 1 : 0.06)
                    .animation(Theme.zoom.delay(n * 0.009), value: on)
            }
        }
        .frame(height: Theme.wave)
        .accessibilityHidden(true)
    }
}
