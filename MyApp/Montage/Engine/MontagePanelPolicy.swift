import CoreGraphics
import Foundation

/// Two or three PHOTO of one scene on screen together (`MontageTemplate.Panels`): each PHOTO keeps its own shot, a new one
/// joins the ones already shown in its own panel, over one still blurred plate of the first. Groups are chosen before the
/// shot lengths (`MontageDirection.panels`), the pixels of every shot are written into the plan (`Shot.panels`).
nonisolated enum MontagePanelPolicy {
    /// Panels of every layout in the order the PHOTO join, output pixels, origin bottom left.
    static let layouts: [(name: String, cells: [CGRect])] = {
        let edge = 28.0, gap = 14.0, w = 1280.0, h = 720.0
        let third = (w - 2 * edge - 2 * gap) / 3, half = (w - 2 * edge - gap) / 2, high = h - 2 * edge
        let wide = (w - 2 * edge - gap) * 0.62, narrow = w - 2 * edge - gap - wide, low = (high - gap) / 2
        let band = half * 0.72
        return [
            ("columns", (0..<3).map { CGRect(x: edge + Double($0) * (third + gap), y: edge, width: third, height: high) }),
            ("leadLeft", [CGRect(x: edge, y: edge, width: wide, height: high),
                          CGRect(x: edge + wide + gap, y: edge + low + gap, width: narrow, height: low),
                          CGRect(x: edge + wide + gap, y: edge, width: narrow, height: low)]),
            // The large panel opens the group on either side: a small one alone leaves the screen empty.
            ("leadRight", [CGRect(x: edge + narrow + gap, y: edge, width: wide, height: high),
                           CGRect(x: edge, y: edge + low + gap, width: narrow, height: low),
                           CGRect(x: edge, y: edge, width: narrow, height: low)]),
            ("pair", (0..<2).map { CGRect(x: edge + Double($0) * (half + gap), y: edge, width: half, height: high) }),
            ("pairWide", (0..<2).map { CGRect(x: edge + Double($0) * (half + gap), y: (h - band) / 2, width: half, height: band) }),
        ]
    }()

    struct Fit { let crop: CGRect; let kept: Double }
    /// Crop of a PHOTO (source pixels) that fills `cell` with every face inside and the subject as central as possible; `kept`
    /// is the smaller of the shares of the PHOTO and of its subject. The subject is the one a shot of its own protects.
    static func fit(_ media: MontageEvidence.Media, cell: CGRect) -> Fit? {
        let samples = CinematicEvidencePolicy.samples(media, selection: .init(mediaID: media.alias, kind: media.kind))
        guard media.kind == "PHOTO", let geometry = CinematicEvidencePolicy.geometryMedia(media, samples: samples).geometry, geometry.width > 0, geometry.height > 0 else { return nil }
        let width = Double(geometry.width), height = Double(geometry.height), aspect = Double(cell.width / cell.height)
        let w = min(width, height * aspect), h = min(height, width / aspect)
        let regions = geometry.regions.filter { $0.sourceTime == nil }
        func pixels(_ r: MontageEvidence.Region) -> CGRect { CGRect(x: r.x * width, y: r.y * height, width: r.width * width, height: r.height * height) }
        let raster = CGRect(x: 0, y: 0, width: width, height: height)
        let faces = regions.filter { $0.kind == "face" }.map { r -> CGRect in
            let box = pixels(r); return box.insetBy(dx: -box.width * 0.2, dy: -box.height * 0.3).intersection(raster)
        }
        let subjects = regions.filter { $0.kind != "face" }.map(pixels)
        let hull = (faces.isEmpty ? subjects : faces).reduce(CGRect.null) { $0.union($1) }
        // Without a subject the crop goes to the PHOTO's people or attention.
        let aim = CinematicEvidencePolicy.interest(media) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let centre = hull.isNull ? CGPoint(x: aim.midX * width, y: aim.midY * height) : CGPoint(x: hull.midX, y: hull.midY)
        let crop = CGRect(x: min(max(Double(centre.x) - w / 2, 0), width - w), y: min(max(Double(centre.y) - h / 2, 0), height - h), width: w, height: h)
        guard faces.allSatisfy({ crop.insetBy(dx: -1, dy: -1).contains($0) }) else { return nil }
        let whole = hull.isNull ? 1 : hull.width * hull.height, inside = hull.isNull ? CGRect.null : crop.intersection(hull)
        return Fit(crop: crop, kept: min(w * h / (width * height), hull.isNull || whole <= 0 ? 1 : inside.width * inside.height / whole))
    }

    /// Groups of the film, in order: runs of PHOTO neighbours inside a scene without a hero and off the film's edges; the
    /// layout that keeps most of its PHOTO, spread over the film, at most `maximum` and one per `every` shots.
    static func groups(_ direction: MontageDirection, library: [String: MontageEvidence.Media]) -> [MontageDirection.PanelGroup] {
        if direction.filmTiming?.lengths != nil { return direction.panels ?? [] }
        let members = direction.scenes.flatMap(\.selections), n = members.count
        // Piles first: they are part of the direction; the panels keep a shot away from them.
        let piled = (direction.piles ?? []).compactMap { pile -> MontageDirection.PanelGroup? in
            guard let first = members.firstIndex(where: { $0.mediaID == pile.first }), first + pile.count <= n,
                  members[first..<(first + pile.count)].map(\.mediaID) == pile else { return nil }
            return .init(first: first, count: pile.count, layout: prints)
        }
        guard let rule = direction.rules.panels else { return piled }
        let limit = min(rule.maximum, n / rule.every) - piled.count
        guard limit > 0 else { return piled }
        var scene: [Int] = []
        for (i, s) in direction.scenes.enumerated() { scene += Array(repeating: i, count: s.selections.count) }
        let free = members.indices.map { i in
            i > 0 && i < n - 1 && members[i].kind == "PHOTO" && !piled.contains { i >= $0.first - 1 && i <= $0.first + $0.count } && FilmArcTiming.role(members[i], heroes: direction.heroes) == nil && library[members[i].mediaID]?.geometry != nil
        }
        struct Candidate { let group: MontageDirection.PanelGroup; let score: Double }
        var candidates: [Candidate] = []
        for first in 1..<max(2, n - 1) {
            for count in [3, 2] where first + count <= n - 1 {
                let range = first..<(first + count)
                guard range.allSatisfy({ free[$0] && scene[$0] == scene[first] }) else { continue }
                // A bright and a dark PHOTO side by side fall apart.
                let light = range.compactMap { i in library[members[i].mediaID]!.samples.compactMap(\.brightness).first }
                let spread = (light.max() ?? 0) - (light.min() ?? 0)
                guard spread <= rule.lightSpread else { continue }
                for layout in layouts where layout.cells.count == count {
                    let fits = zip(range, layout.cells).map { fit(library[members[$0].mediaID]!, cell: $1) }
                    guard fits.allSatisfy({ ($0?.kept ?? 0) >= rule.kept }) else { continue }
                    let score = fits.reduce(0) { $0 + $1!.kept } / Double(count) + (count == 3 ? 0.15 : 0) - spread
                    candidates.append(.init(group: .init(first: first, count: count, layout: layout.name), score: score))
                }
            }
        }
        var chosen: [Candidate] = []
        func pick(_ open: [Candidate], _ score: (Candidate) -> Double) {
            // The same layout twice in a row only without another.
            let fresh = open.filter { $0.group.layout != chosen.last?.group.layout }
            if let best = (fresh.isEmpty ? open : fresh).max(by: { score($0) < score($1) }) { chosen.append(best) }
        }
        for part in 0..<limit {
            let centre = Double(n) * (Double(part) + 0.5) / Double(limit), reach = Double(n) / Double(limit) / 2
            let open = candidates.filter { c in
                abs(Double(c.group.first) + Double(c.group.count) / 2 - centre) <= reach &&
                    chosen.allSatisfy { c.group.first >= $0.group.first + $0.group.count + 1 || $0.group.first >= c.group.first + c.group.count + 1 }
            }
            pick(open, \.score)
        }
        // A part of the film without a possible group gives its place to another part, two shots away at least.
        while chosen.count < limit {
            let count = chosen.count
            pick(candidates.filter { c in
                chosen.allSatisfy { c.group.first >= $0.group.first + $0.group.count + 2 || $0.group.first >= c.group.first + c.group.count + 2 }
            }, \.score)
            if chosen.count == count { break }
        }
        return (piled + chosen.map(\.group)).sorted { $0.first < $1.first }
    }

    // MARK: Prints

    static let prints = "prints"

    /// Piles of the film (`MontageTemplate.Pile`) out of the materials it keeps: two or three PHOTO of one scene, no hero and
    /// not on the film's edge, look-alikes by `distance` (their mean); the closest ones first, three before two, people before views. A pile
    /// before the last shot comes from the second half of the film, the later scene first, and leaves its scene a material.
    static func piles(_ direction: MontageDirection, library: [String: MontageEvidence.Media], distance: (String, String) -> Double?) -> [[String]] {
        guard let rule = direction.rules.pile else { return [] }
        let count = direction.scenes.reduce(0) { $0 + $1.selections.count }
        struct Candidate { let ids: [String]; let place: Double; let score: Double }
        var candidates: [Candidate] = [], first = 0
        for scene in direction.scenes {
            let free = scene.selections.indices.filter { i in
                let member = scene.selections[i], place = first + i
                return place > 0 && place < count - 1 && member.kind == "PHOTO" && FilmArcTiming.role(member, heroes: direction.heroes) == nil
                    && library[member.mediaID].flatMap { print($0, place: 0, pile: 0, rule: rule) }.map { $0.fit.kept >= rule.prints.kept } == true
            }
            func add(_ places: [Int]) {
                // In capture order nothing changes places.
                if direction.capturedOrder == true, places.last! - places.first! != places.count - 1 { return }
                if rule.beforeLast, scene.selections.count == places.count { return }
                let ids = places.map { scene.selections[$0].mediaID }
                let pairs = ids.indices.flatMap { a in ids.indices.filter { $0 > a }.map { distance(ids[a], ids[$0]) ?? .infinity } }
                let mean = pairs.reduce(0, +) / Double(pairs.count)
                guard mean < rule.likeness, pairs.max()! < rule.likeness + 0.1 else { return }
                let place = Double(first + places[0]) / Double(count)
                guard !rule.beforeLast || place >= 0.5 else { return }
                candidates.append(.init(ids: ids, place: place, score: mean - (places.count == 3 ? 0.15 : 0) - (rule.beforeLast ? place : 0)
                    + 0.4 * places.reduce(0) { $0 + MontageFramingPolicy.width(library[scene.selections[$1].mediaID]!) } / Double(places.count)))
            }
            for a in free { for b in free where b > a { add([a, b]); for c in free where c > b { add([a, b, c]) } } }
            first += scene.selections.count
        }
        var chosen: [Candidate] = []
        for candidate in candidates.sorted(by: { $0.score == $1.score ? $0.place < $1.place : $0.score < $1.score }) where chosen.count < rule.maximum {
            if chosen.allSatisfy({ abs($0.place - candidate.place) >= 0.3 }) { chosen.append(candidate) }
        }
        return chosen.sorted { $0.place < $1.place }.map(\.ids)
    }

    /// The PHOTO of every pile stand together: at the place of the first one, or right before the film's last shot. A pile
    /// that lost a PHOTO on the way is no pile.
    static func gathering(_ direction: MontageDirection) -> MontageDirection {
        guard let rule = direction.rules.pile, let piles = direction.piles else { return direction }
        var result = direction
        result.piles = []
        for pile in piles {
            let members = result.scenes.flatMap(\.selections).filter { pile.contains($0.mediaID) }
            guard members.count == pile.count, let home = result.scenes.firstIndex(where: { $0.selections.contains(members[0]) }) else { continue }
            let before = result.scenes[home].selections.firstIndex(of: members[0])!
            for s in result.scenes.indices { result.scenes[s] = result.scenes[s].with(result.scenes[s].selections.filter { !members.contains($0) }) }
            let target = rule.beforeLast ? result.scenes.count - 1 : home
            var list = result.scenes[target].selections
            list.insert(contentsOf: members, at: rule.beforeLast ? max(0, list.count - 1) : before)
            result.scenes[target] = result.scenes[target].with(list)
            result.piles!.append(members.map(\.mediaID))
        }
        if result.piles!.isEmpty { result.piles = nil }
        return result
    }

    /// Cell and tilt of a print by its place on the pile: left, right, then across both; every other pile starts on the right.
    /// The whole paper stays inside the frame.
    static func print(_ media: MontageEvidence.Media, place: Int, pile: Int, rule: MontageTemplate.Pile) -> (cell: CGRect, angle: Double, fit: Fit)? {
        guard let geometry = media.geometry, geometry.width > 0, geometry.height > 0 else { return nil }
        let portrait = geometry.height > geometry.width, border = rule.prints.border
        let height = portrait ? rule.portrait : rule.landscape, width = (portrait ? 0.78 : 1.36) * height
        let side = pile % 2 == 0 ? 1.0 : -1, x = [-0.17, 0.17, 0.0][place] * side
        let size = rule.angle.lowerBound + (rule.angle.upperBound - rule.angle.lowerBound) * abs(FilmArcTiming.noise(pile * 3 + place))
        let angle = (place % 2 == 0 ? 1.0 : -1) * side * size
        let turn = abs(angle) * .pi / 180, w = width + 2 * border, h = height + 2 * border + rule.foot
        let halfW = (w * cos(turn) + h * sin(turn)) / 2 + 6, halfH = (w * sin(turn) + h * cos(turn)) / 2 + 6
        let centreX = min(1280 - halfW, max(halfW, 640 + x * 1280)), centreY = min(720 - halfH, max(halfH, 360 + [6.0, -6, 2][place])) + rule.foot / 2
        let cell = CGRect(x: (centreX - width / 2).rounded(), y: (centreY - height / 2).rounded(), width: width.rounded(), height: height.rounded())
        return fit(media, cell: cell).map { (cell, angle, $0) }
    }

    /// The place of film position `i` in its group: 0-based index and count.
    static func place(_ i: Int, in groups: [MontageDirection.PanelGroup]?) -> (index: Int, count: Int)? {
        groups?.first { i >= $0.first && i < $0.first + $0.count }.map { (i - $0.first, $0.count) }
    }

    /// Panels of the shot at film position `i`: the group's PHOTO up to its own (last). One slow push per panel runs from
    /// its entry to the end of the group.
    static func panels(at i: Int, direction: MontageDirection, shots: [MontagePlan.Shot], library: [String: MontageEvidence.Media]) throws -> [MontagePlan.Panel]? {
        guard let group = direction.panels?.first(where: { i >= $0.first && i < $0.first + $0.count }), let rule = direction.rules(of: group) else { return nil }
        let pile = group.layout == prints ? direction.rules.pile : nil, number = direction.panels!.filter { $0.layout == prints }.firstIndex(of: group) ?? 0
        let cells = layouts.first { $0.name == group.layout }?.cells ?? []
        guard pile != nil || cells.count == group.count, (1...3).contains(group.count), shots.indices.contains(group.first + group.count - 1) else {
            throw MontageEngineError.invalid("Unknown panel layout \(group.layout)")
        }
        let end = shots[group.first + group.count - 1].endFrame
        return try (group.first...i).map { k in
            let shot = shots[k], place = k - group.first
            guard let media = library[shot.selection.mediaID], let geometry = media.geometry,
                  let (cell, angle, fit) = pile.map({ print(media, place: place, pile: number, rule: $0).map { ($0.cell, Optional($0.angle), $0.fit) } })
                    ?? fit(media, cell: cells[place]).map({ (cells[place], nil, $0) }) else {
                throw MontageEngineError.invalid("Panel PHOTO \(shot.selection.mediaID) does not fit its panel")
            }
            func affine(_ crop: CGRect) -> [Double] {
                let s = Double(cell.width / crop.width)
                return [s, 0, 0, s, Double(cell.minX) - s * Double(crop.minX), Double(cell.minY) - s * Double(crop.minY)]
            }
            let near = fit.crop.insetBy(dx: fit.crop.width * rule.zoom / 2, dy: fit.crop.height * rule.zoom / 2)
            return MontagePlan.Panel(canonicalID: shot.canonicalID, sourceWidth: geometry.width, sourceHeight: geometry.height,
                                     cell: [cell.minX, cell.minY, cell.width, cell.height].map(Double.init), affineEndpoints: [affine(fit.crop), affine(near)],
                                     startFrame: shot.startFrame, endFrame: end, enterFrames: k == group.first && pile == nil ? 0 : rule.enterFrames, border: rule.border, color: shot.color,
                                     angle: angle, foot: pile?.foot)
        }
    }

    /// Executable panels: cells inside the frame, disjoint in a grid, every cell covered by its PHOTO at both ends of its move.
    static func validate(_ shot: MontagePlan.Shot) throws {
        guard let panels = shot.panels else { return }
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 720), cells = panels.compactMap(\.rect)
        guard shot.selection.kind == "PHOTO", shot.camera.movement == "locked", (1...3).contains(panels.count), cells.count == panels.count,
              panels.last?.canonicalID == shot.canonicalID, panels.last?.startFrame == shot.startFrame, Set(panels.map(\.canonicalID)).count == panels.count,
              zip(cells, panels).allSatisfy({ (0...20).contains($1.border) && ($1.foot ?? 0) >= 0 && abs($1.angle ?? 0) <= 8 && frame.contains($0.insetBy(dx: -$1.border, dy: -$1.border)) }),
              cells.indices.allSatisfy({ i in cells.indices.allSatisfy { i == $0 || panels[i].angle != nil || !cells[i].intersects(cells[$0]) } }),
              panels.allSatisfy({ $0.startFrame <= shot.startFrame && $0.endFrame >= shot.endFrame && $0.enterFrames >= 0 && $0.enterFrames <= $0.endFrame - $0.startFrame }) else {
            throw MontageEngineError.invalid("Invalid panels at occurrence \(shot.occurrence)")
        }
        for (panel, cell) in zip(panels, cells) {
            for v in panel.affineEndpoints {
                guard v.count == 6, v.allSatisfy(\.isFinite), v[0] > 0, v[0] == v[3], v[1] == 0, v[2] == 0,
                      CGRect(x: 0, y: 0, width: panel.sourceWidth, height: panel.sourceHeight)
                        .applying(.init(a: v[0], b: 0, c: 0, d: v[3], tx: v[4], ty: v[5])).insetBy(dx: -0.01, dy: -0.01).contains(cell) else {
                    throw MontageEngineError.invalid("Panel not covered by its PHOTO at occurrence \(shot.occurrence)")
                }
            }
        }
    }
}

nonisolated extension MontagePlan.Panel {
    var rect: CGRect? { cell.count == 4 && cell.allSatisfy(\.isFinite) && cell[2] > 0 && cell[3] > 0 ? CGRect(x: cell[0], y: cell[1], width: cell[2], height: cell[3]) : nil }
}
