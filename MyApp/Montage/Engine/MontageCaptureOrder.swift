import AVFoundation
import Foundation
import ImageIO

/// Materials in the order they were shot (`MontageTemplate.Order.captured`), before the engine plans the film: only when
/// every one of them carries a capture time written by the camera (file dates are never read); otherwise Gemma's order stays.
nonisolated enum MontageCaptureOrder {
    /// The whole film by time. Chapters keep their number and are cut at the longest pauses; a chapter takes title and MOOD
    /// of the scene most of its materials come from. OPEN / CLOSE no longer move materials to the edges. nil: a time is missing.
    static func ordering(_ direction: MontageDirection, times: [String: Date]) -> MontageDirection? {
        struct Member { let scene: Int; let selection: MontageDirection.Selection; let time: Date }
        let flat = direction.scenes.enumerated().flatMap { s, scene in scene.selections.map { (s, $0) } }
        let members = flat.compactMap { s, selection in times[selection.mediaID].map { Member(scene: s, selection: selection, time: $0) } }
        guard members.count > 1, members.count == flat.count else { return nil }
        // Events of one VIDEO keep their order inside it (same time, stable by position).
        let sorted = members.enumerated().sorted { $0.element.time == $1.element.time ? $0.offset < $1.offset : $0.element.time < $1.element.time }.map(\.element)
        let gaps = sorted.indices.dropFirst().map { (cut: $0, pause: sorted[$0].time.timeIntervalSince(sorted[$0 - 1].time)) }
        let cuts = gaps.filter { $0.pause > 0 }.sorted { $0.pause == $1.pause ? $0.cut < $1.cut : $0.pause > $1.pause }.prefix(direction.scenes.count - 1).map(\.cut).sorted()
        let edges = [0] + cuts + [sorted.count]
        var result = direction
        result.scenes = zip(edges, edges.dropFirst()).enumerated().map { index, edge in
            let part = sorted[edge.0..<edge.1]
            let counts = Dictionary(grouping: part, by: \.scene).mapValues(\.count)
            let main = direction.scenes[counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!.key]
            return .init(id: direction.scenes[index].id, title: main.title, seconds: 0, mood: main.mood, selections: part.map(\.selection))
        }
        result.capturedOrder = true
        return result
    }

    /// Capture time of a source: EXIF DateTimeOriginal of a PHOTO (camera clock), QuickTime creation date of a VIDEO.
    static func time(of url: URL, kind: String) async -> Date? {
        guard kind == "PHOTO" else {
            guard let items = try? await AVURLAsset(url: url).load(.metadata) else { return nil }
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeMetadataCreationDate) {
                // The local clock of the camera, as in EXIF: the offset is dropped.
                if let text = try? await item.load(.stringValue), text.count >= 19 { return parse(String(text.prefix(19)), format: "yyyy-MM-dd'T'HH:mm:ss") }
            }
            return nil
        }
        return photoTime(url)
    }
    static func photoTime(_ url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        return parse(text, format: "yyyy:MM:dd HH:mm:ss")
    }
    static func parse(_ text: String, format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: "UTC"); formatter.dateFormat = format
        // A clock that was never set gives a date before digital cameras, a wrong one a date still to come: no capture time.
        return formatter.date(from: text).flatMap { $0 > Date(timeIntervalSince1970: 788_918_400) && $0 < .now + 86_400 ? $0 : nil }
    }
}
