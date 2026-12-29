import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Plays the film on the screen.
@Observable final class MoviePlayer {
    @ObservationIgnored let player = AVPlayer()
    private(set) var position = 0.0
    private(set) var isPlaying = false
    private var seconds = 0.0
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var observer: Any?

    init() {
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying else { return }
                self.position = min(self.seconds, time.seconds)
                if self.position >= self.seconds - 0.05 { self.play(false) }
            }
        }
    }

    func load(_ cut: Movie.Cut, at position: Double, plays: Bool) {
        seconds = cut.seconds
        if url != cut.url { url = cut.url; player.replaceCurrentItem(with: AVPlayerItem(url: cut.url)) }
        seek(position)
        play(plays)
    }

    func play(_ on: Bool) {
        if on, position >= seconds - 0.05 { seek(0) }
        isPlaying = on
        if on { player.play() } else { player.pause() }
    }

    func seek(_ position: Double) {
        self.position = min(max(0, seconds - 0.02), max(0, position))
        player.seek(to: CMTime(seconds: self.position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView {
        let view = NSView(), layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// The film as a file with a name of its own: dragged out of the window or shared.
struct MovieFile: Transferable {
    /// The system adds the extension.
    static let name = "Movie"
    let url: URL
    /// The mark by which the window knows its own film and does not take it for a video of the user.
    static let mark = UTType(importedAs: "com.artaxdj.Aftermovie.film")
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Movie) { SentTransferredFile($0.url) }.suggestedFileName(name)
        DataRepresentation(exportedContentType: mark) { _ in Data() }.visibility(.ownProcess)
    }
}

/// The Save dialog.
enum SavePanel {
    static func run(_ store: MovieStore) {
        guard let film = store.movie, store.screen == .done else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = MovieFile.name + ".mp4"
        panel.directoryURL = URL.moviesDirectory
        if panel.runModal() == .OK, let url = panel.url { store.save(film, to: url) }
    }
}
