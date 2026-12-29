import Foundation
import ImageIO
import Synchronization
import Vision

/// Look-alike PHOTO next to each other are moved apart inside their chapter (`MontageTemplate.similar`), before the engine
/// plans the film; chapters keep their materials and their order.
nonisolated enum MontageSimilarity {
    /// Likeness of two VIDEO in a row (`MontageTemplate.spreadsVideo`), on the scale of `limit` − distance.
    static let videoRun = 0.2
    /// Prints closer than this are the same shot once more, and it may not stand within this many places of the first.
    static let same = 0.38, near = 3
    /// Vision's print of a whole picture; never mutated after Vision returns it.
    struct Print: @unchecked Sendable {
        let observation: VNFeaturePrintObservation
        func distance(to other: Print) -> Double? {
            var value: Float = 0
            return (try? observation.computeDistance(&value, to: other.observation)) != nil && value.isFinite ? Double(value) : nil
        }
    }
    static func print(_ source: CGImageSource) -> Print? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 448,
                       kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR] as [CFString: Any]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        return (request.results?.first as? VNFeaturePrintObservation).map(Print.init)
    }
    /// Vision blocks its thread and needs free ones to go on: a few workers outside the cooperative pool.
    static func prints(_ pictures: [String: @Sendable () -> CGImageSource?]) async -> [String: Print] {
        let list = Array(pictures), workers = 4
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Mutex<[String: Print]>([:])
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    for i in stride(from: worker, to: list.count, by: workers) {
                        let value = autoreleasepool { list[i].value().flatMap(print) }
                        result.withLock { $0[list[i].key] = value }
                    }
                }
                done.resume(returning: result.withLock { $0 })
            }
        }
    }

    /// The superfluous one of the two closest repeats in the film, nil without any: the lesser of the two (PEAK, another hero,
    /// a pile, a VIDEO, a PHOTO), else the later. The PHOTO of one pile are look-alikes on purpose.
    static func repeated(_ film: MontageDirection, distance: (MontageDirection.Selection, MontageDirection.Selection) -> Double?)
        -> (leaves: MontageDirection.Selection, twin: MontageDirection.Selection, distance: Double)? {
        let shots = film.scenes.flatMap(\.selections)
        func pile(_ shot: MontageDirection.Selection) -> [String]? { shot.kind == "PHOTO" ? film.piles?.first { $0.contains(shot.mediaID) } : nil }
        func weight(_ shot: MontageDirection.Selection) -> Int {
            switch FilmArcTiming.role(shot, heroes: film.heroes) { case "PEAK": 4; case nil: pile(shot) != nil ? 2 : shot.kind == "VIDEO" ? 1 : 0; default: 3 }
        }
        var found: (leaves: MontageDirection.Selection, twin: MontageDirection.Selection, distance: Double)?
        for a in shots.indices {
            for b in shots.indices where b > a && b - a <= near {
                if let own = pile(shots[a]), own == pile(shots[b]) { continue }
                guard let value = shots[a] == shots[b] ? 0 : distance(shots[a], shots[b]), value < min(same, found?.distance ?? .infinity) else { continue }
                found = weight(shots[b]) > weight(shots[a]) ? (shots[a], shots[b], value) : (shots[b], shots[a], value)
            }
        }
        return found
    }

    /// `spreading` for the materials the film will take: `selecting` (the engine's selection) says which stay and where the
    /// heroes go, and that depends on the order, so the order is refined on its result; the film with the least likeness of
    /// neighbours wins. nil: nothing better than Gemma's order.
    static func arranging(_ direction: MontageDirection, limit: Double, distance: (String, String) -> Double?,
                          selecting: (MontageDirection) -> MontageDirection) -> MontageDirection? {
        func film(_ direction: MontageDirection) -> [MontageDirection.Selection] { selecting(direction).scenes.flatMap(\.selections) }
        func likeness(_ list: [MontageDirection.Selection]) -> Double {
            zip(list, list.dropFirst()).reduce(0) { sum, pair in sum + (distance(pair.0.mediaID, pair.1.mediaID).map { max(0, limit - $0) } ?? 0) }
        }
        var shown = film(direction), least = likeness(shown), current = direction, best: MontageDirection?
        for _ in 0..<4 where least > 0 {
            let kept = Set(shown.map(FilmArcTiming.label))
            guard let next = spreading(current, limit: limit, distance: distance, counting: { kept.contains(FilmArcTiming.label($0)) }) else { break }
            shown = film(next)
            current = next
            if likeness(shown) < least - 0.03 { least = likeness(shown); best = next }
        }
        return best
    }

    /// Every chapter takes the order of its materials with the least likeness of neighbours, the last material of the chapter
    /// before included: Σ (limit − distance) of the pairs closer than `limit`; among equals the order closest to Gemma's.
    /// Chapters over five materials improve by swaps. The OPEN hero stays first in the first chapter, CLOSE last in the last.
    /// Only `counting` materials are neighbours. nil: nothing to move.
    static func spreading(_ direction: MontageDirection, limit: Double, distance: (String, String) -> Double?,
                          counting: (MontageDirection.Selection) -> Bool = { _ in true }) -> MontageDirection? {
        func likeness(_ a: MontageDirection.Selection, _ b: MontageDirection.Selection) -> Double {
            distance(a.mediaID, b.mediaID).map { max(0, limit - $0) } ?? 0
        }
        var before: [MontageDirection.Selection] = [], changed = false, result = direction
        for s in direction.scenes.indices {
            let scene = direction.scenes[s].selections
            func fixed(_ role: String) -> Int? { scene.firstIndex { FilmArcTiming.role($0, heroes: direction.heroes) == role } }
            let opening = s == 0 ? fixed("OPEN") : nil, closing = s == direction.scenes.count - 1 ? fixed("CLOSE") : nil
            func cost(_ order: [Int]) -> Double {
                if let opening, order.first != opening { return .infinity }
                if let closing, order.last != closing { return .infinity }
                let own = order.map { scene[$0] }.filter(counting), chain = before.suffix(1) + own
                let moves = order.enumerated().reduce(0) { $0 + abs($1.offset - $1.element) }
                return zip(chain, chain.dropFirst()).reduce(0) { $0 + likeness($1.0, $1.1) } + 0.005 * Double(moves)
            }
            // The edge heroes already in place: what the engine would do with them anyway.
            var start = Array(scene.indices)
            if let opening { start.removeAll { $0 == opening }; start.insert(opening, at: 0) }
            if let closing, closing != opening { start.removeAll { $0 == closing }; start.append(closing) }
            var best = start, least = cost(start)
            if scene.count <= 5 {
                for order in permutations(start) where cost(order) < least - 0.03 { best = order; least = cost(order) }
            } else {
                var moved = true, rounds = 0
                while moved, rounds < 20 {
                    moved = false; rounds += 1
                    for i in best.indices { for j in best.indices where j > i {
                        var order = best
                        order.swapAt(i, j)
                        if cost(order) < least - 0.03 { best = order; least = cost(order); moved = true }
                    } }
                }
            }
            if best != start { result.scenes[s] = direction.scenes[s].with(best.map { scene[$0] }); changed = true }
            before += result.scenes[s].selections.filter(counting)
        }
        return changed ? result : nil
    }
    private static func permutations(_ items: [Int]) -> [[Int]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { i -> [[Int]] in
            var rest = items
            let first = rest.remove(at: i)
            return permutations(rest).map { [first] + $0 }
        }
    }
}
