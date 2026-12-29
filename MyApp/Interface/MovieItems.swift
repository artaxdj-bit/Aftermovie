import CoreGraphics
import Foundation
import Observation

/// What the screens show. Only `MovieStore` makes and changes these.

@Observable final class Photo: Identifiable {
    enum Mark { case waiting, now, seen }
    /// Canonical path of the file.
    let id: String
    let picture: CGImage
    let soft: CGImage
    /// "0:12" of a video; nil for a photo.
    let length: String?
    /// Place among the files dropped together, for the flight into the grid.
    let place: Int
    var mediaID: UUID?
    var mark = Mark.waiting
    /// In the film being made or not; nil: not chosen yet.
    var chosen: Bool?
    @ObservationIgnored var arrived = false
    var aspect: Double { Double(picture.width) / Double(picture.height) }

    init(id: String, picture: MediaPictures.Picture, place: Int) {
        self.id = id
        self.picture = picture.image
        soft = picture.soft
        length = picture.seconds.map { Movie.clock(max(1, $0.rounded())) }
        self.place = place
    }
}

/// One film in the chat. Remove shot changes its cut; the card stays the same.
@Observable final class Movie: Identifiable {
    struct Shot: Identifiable {
        /// Stays the same when another shot is removed.
        var id = UUID()
        let start: Double
        let length: Double
        let picture: CGImage?
    }
    struct Cut {
        let revision: UUID
        let url: URL
        var shots: [Shot]
        let poster: CGImage?
        let soft: [CGImage?]
        var seconds: Double { shots.last.map { $0.start + $0.length } ?? 0 }
    }
    let style: String
    var cut: Cut
    init(style: String, cut: Cut) { self.style = style; self.cut = cut }

    static func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
}

struct Message: Identifiable {
    struct Suggestion: Identifiable {
        let title: String
        /// What is asked for; nil: the title itself.
        var request: String?
        var id: String { title }
    }
    enum Kind { case user(String), app(String), movie(Movie), suggestions([Suggestion]) }
    let id = UUID()
    let kind: Kind
}

/// A film made earlier, for Open Recent.
struct RecentMovie: Identifiable {
    let folder: URL
    let name: String
    var id: URL { folder }
}

/// Auto (`id` nil) and the templates, in the order of the cards.
struct Style: Identifiable, Equatable {
    let id: String?
    let title: String
    let hint: String

    static let all = [
        Style(id: nil, title: String(localized: "Auto"), hint: String(localized: "Picks a style from your words")),
        template("STORY", String(localized: "Several photos on screen")),
        template("ROMANCE", String(localized: "Shots melt into each other")),
        template("CINEMA", String(localized: "A calm pace, like a film")),
        template("DRIVE", String(localized: "Fast cuts on the beat")),
        template("CELEBRATION", String(localized: "A flash, and the moment freezes")),
    ]
    private static func template(_ id: String, _ hint: String) -> Style { Style(id: id, title: title(id), hint: hint) }
    static func title(_ id: String?) -> String { MontageTemplate.named(id)?.title ?? MontageTemplate.cinema.title }
}

/// The first launch: the models on their way to this Mac.
struct Setup {
    struct Row: Identifiable { let id: String; let name: String; let received: Int; let size: Int; let page: URL; let license: URL }
    let state: ModelDownload.State
    let received: Int
    let size: Int
    let minutes: Int?
    let rows: [Row]
    /// Gigabytes of this Mac's memory when they are fewer than the models want.
    let memory: Int?
    static func gigabytes(_ bytes: Int) -> String { (Double(bytes) / 1e9).formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier: "en_US"))) }
}

struct Status: Equatable {
    let text: String
    /// 0…1 and the seconds it takes the bar to get there; nil: no bar.
    var progress: Double?
    var seconds = 0.4
}

struct Toast: Identifiable {
    let id = UUID()
    let text: String
    var undo: (() -> Void)?
}
