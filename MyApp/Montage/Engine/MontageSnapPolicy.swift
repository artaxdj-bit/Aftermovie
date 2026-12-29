import AVFoundation
import Vision

/// «Щёлк» (`MontageTemplate.snap`): a VIDEO plays, a soft flash falls on a strong beat and the picture stands still as a
/// snapshot in a thin white frame until the cut. Decided on the finished plan, from the source pixels: only a sharp
/// frame with a face that stands whole inside the white frame; without one near the beat there is no snap. The Trim, the shot lengths and the cuts stay as they are.
nonisolated enum MontageSnapPolicy {
    struct Candidate { let shot: Int; let snap: MontagePlan.Shot.Snap; let filmFrame: Int }

    static func snapping(_ plan: MontagePlan, evidence: MontageEvidence, sources: [UUID: URL]) async throws -> MontagePlan {
        guard let rules = plan.direction.rules.snap else { return plan }
        let library = Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) })
        // Strong beats: the bar starts and the middles of the bars; a film without a track has none and takes its cuts.
        let bars = plan.direction.music?.bars ?? []
        let strong = bars.map { ($0, true) } + zip(bars, bars.dropFirst()).map { (($0 + $1) / 2, false) }
        var videos: [Candidate] = [], photos: [Candidate] = [], refused: [String] = []
        for (i, shot) in plan.shots.enumerated().dropFirst().dropLast() where shot.panels == nil {
            try Task.checkCancellation()
            guard let url = sources[shot.canonicalID], MontagePeakPolicy.people(shot.selection, library[shot.selection.mediaID]).count > 0 else { continue }
            let frames = shot.endFrame - shot.startFrame
            func snap(_ flash: Int, _ held: Int?) -> MontagePlan.Shot.Snap {
                .init(flashFrame: flash, heldFrame: held, light: rules.light, scale: rules.scale, border: rules.border)
            }
            if let trim = shot.trim {
                let start = Double(shot.startFrame) / 30, end = Double(shot.endFrame) / 30
                let beats = (bars.isEmpty ? [(end - 1, true)] : strong).filter { rules.hold.contains(end - $0.0) && $0.0 - start >= rules.play }
                    .sorted { abs(end - $0.0 - 1) - ($0.1 ? 0.25 : 0) < abs(end - $1.0 - 1) - ($1.1 ? 0.25 : 0) }
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 960)
                generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
                var reason = "no strong beat"
                for beat in beats {
                    let flash = Int((beat.0 * 30).rounded()) - shot.startFrame
                    let seconds = (flash..<min(frames - 1, flash + rules.search)).map { trim.sourceStart + Double($0) / Double(frames) * (trim.sourceEnd - trim.sourceStart) }
                    var measured: [(frame: Int, sharpness: Double)] = [], seen = false
                    for (k, second) in seconds.enumerated() {
                        guard let image = try? await generator.image(at: CMTime(seconds: second, preferredTimescale: 60000)).image, let face = face(image) else { continue }
                        seen = true
                        if whole(face, in: shot, from: flash) { measured.append((flash + k, sharpness(image, in: face))) }
                    }
                    // The first of the sharp ones: the picture does not jump ahead for a hair of sharpness.
                    let sharpest = measured.map(\.sharpness).max() ?? 0
                    let best = measured.first { $0.sharpness >= 0.9 * sharpest }
                    guard let best, best.sharpness >= rules.sharpness else { reason = best.map { String(format: "sharpness %.2f", $0.sharpness) } ?? (seen ? "the face is cut" : "no clear face"); continue }
                    reason = ""
                    videos.append(.init(shot: i, snap: snap(flash, best.frame), filmFrame: shot.startFrame + flash))
                    break
                }
                if !reason.isEmpty { refused.append("\(FilmArcTiming.label(shot.selection)) \(reason)") }
            } else if FilmArcTiming.role(shot.selection, heroes: plan.direction.heroes) != "PEAK",
                      bars.isEmpty || strong.contains(where: { abs($0.0 - Double(shot.startFrame) / 30) < 0.05 }),
                      let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = RenderPreflight.orientedImage(source: source, maximumPixels: 960),
                      let face = face(image), whole(face, in: shot, from: 0), sharpness(image, in: face) >= rules.sharpness {
                photos.append(.init(shot: i, snap: snap(0, nil), filmFrame: shot.startFrame))
            }
        }
        let seconds = Double(plan.durationFrames) / 30, apart = Int((rules.apart * 30).rounded())
        let least = Int((seconds / 60 * rules.perMinute.lowerBound).rounded(.up)), most = max(1, Int(seconds / 60 * rules.perMinute.upperBound))
        var chosen = spread(videos, most: most, apart: apart, film: plan.durationFrames)
        // Few VIDEO: PHOTO that come up with the same flash, up to the least number.
        if chosen.count < least {
            for photo in photos.sorted(by: { a, b in gap(a, chosen, plan.durationFrames) > gap(b, chosen, plan.durationFrames) }) where chosen.count < least {
                if chosen.allSatisfy({ abs($0.filmFrame - photo.filmFrame) >= apart }) { chosen.append(photo) }
            }
        }
        var result = plan
        for candidate in chosen {
            result.shots[candidate.shot].snap = candidate.snap
            result.shots[candidate.shot].rendererRequirements.append("From frame \(candidate.snap.flashFrame) show the picture as a snapshot in a white frame after one soft flash\(candidate.snap.heldFrame.map { ", held on frame \($0)" } ?? "").")
        }
        let list = chosen.sorted { $0.filmFrame < $1.filmFrame }.map { "\(FilmArcTiming.label(plan.shots[$0.shot].selection)) at \(String(format: "%.2f", Double($0.filmFrame) / 30)) s" }
        if let id = GenerateWorkflow.current?.begin("Snap: \(list.isEmpty ? "no sharp frame with a whole face" : list.joined(separator: ", ")) (\(videos.count) VIDEO, \(photos.count) PHOTO could)") { GenerateWorkflow.current?.end(id, detail: refused.isEmpty ? nil : "Not: " + refused.joined(separator: ", ")) }
        return result
    }

    /// Distance to the nearest chosen snap and to the ends of the film.
    private static func gap(_ candidate: Candidate, _ chosen: [Candidate], _ film: Int) -> Int {
        (chosen.map { abs($0.filmFrame - candidate.filmFrame) } + [candidate.filmFrame, film - candidate.filmFrame]).min()!
    }
    /// The most candidates `apart` frames from each other, at most `most`; among equal counts the widest spread over the film.
    static func spread(_ candidates: [Candidate], most: Int, apart: Int, film: Int) -> [Candidate] {
        var best: (list: [Candidate], gap: Int) = ([], 0)
        func take(_ list: [Candidate], from: Int) {
            let width = list.isEmpty ? 0 : zip(list, list.dropFirst()).map { $1.filmFrame - $0.filmFrame }.min() ?? min(list[0].filmFrame, film - list[0].filmFrame)
            if list.count > best.list.count || (list.count == best.list.count && width > best.gap) { best = (list, width) }
            guard list.count < most else { return }
            for i in candidates.indices.dropFirst(from) where list.last.map({ candidates[i].filmFrame - $0.filmFrame >= apart }) ?? true { take(list + [candidates[i]], from: i + 1) }
        }
        take([], from: 0)
        return best.list
    }

    /// The largest face of the picture, normalized, origin bottom left. nil: none, too small to matter, or a poor one by
    /// Vision's capture quality (blurred, turned away, hidden, in the dark).
    static func face(_ image: CGImage) -> CGRect? {
        let faces = VNDetectFaceCaptureQualityRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([faces])) != nil else { return nil }
        let largest = (faces.results ?? []).filter { $0.boundingBox.height >= 0.08 }.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }
        return largest.flatMap { ($0.faceCaptureQuality ?? 0) >= 0.25 ? $0.boundingBox : nil }
    }
    /// The face with a little air (Vision's box ends at the brow and the cheeks) lies inside what the shot shows of the picture, from frame `from` to the cut.
    static func whole(_ face: CGRect, in shot: MontagePlan.Shot, from: Int) -> Bool {
        guard let width = shot.composition.sourceWidth, let height = shot.composition.sourceHeight else { return false }
        let size = CGSize(width: Double(width), height: Double(height)), path = MontageShotExecution.cameraPath(shot)
        let head = CGRect(x: (face.minX - 0.1 * face.width) * size.width, y: (face.minY - 0.05 * face.height) * size.height,
                          width: 1.2 * face.width * size.width, height: 1.25 * face.height * size.height)
        return [from, shot.endFrame - shot.startFrame - 1].allSatisfy { frame in
            guard let matrix = try? path.evaluate(at: Double(frame) / 30).sourceToOutput else { return false }
            return CGRect(origin: .zero, size: size).applying(matrix).intersection(CGRect(x: 0, y: 0, width: 1280, height: 720)).contains(head.applying(matrix))
        }
    }
    /// Fine detail against the contrast of the box, the strongest tenth of the Laplacian / the spread of the light. A large box is
    /// reduced to 240 pixels, so that near and far faces are judged alike.
    static func sharpness(_ image: CGImage, in box: CGRect) -> Double {
        let scale = min(1, 240 / max(1, Double(image.width) * box.width, Double(image.height) * box.height)), w = Int(Double(image.width) * scale), h = Int(Double(image.height) * scale)
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard w > 8, h > 8, let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // The rows of the context go from the top.
        let xs = max(1, Int(box.minX * Double(w)))..<min(w - 1, max(2, Int(box.maxX * Double(w)))), ys = max(1, Int((1 - box.maxY) * Double(h)))..<min(h - 1, max(2, Int((1 - box.minY) * Double(h))))
        guard xs.count > 4, ys.count > 4 else { return 0 }
        var edges: [Double] = [], sum = 0.0, squares = 0.0
        for y in ys { for x in xs {
            func p(_ dx: Int, _ dy: Int) -> Double { Double(pixels[(y + dy) * w + x + dx]) }
            edges.append(abs(4 * p(0, 0) - p(-1, 0) - p(1, 0) - p(0, -1) - p(0, 1)))
            sum += p(0, 0); squares += p(0, 0) * p(0, 0)
        } }
        let n = Double(edges.count), light = max(0, squares / n - (sum / n) * (sum / n)).squareRoot()
        let top = edges.sorted(by: >).prefix(max(1, edges.count / 10))
        return light < 4 ? 0 : top.reduce(0, +) / Double(top.count) / light
    }
}
