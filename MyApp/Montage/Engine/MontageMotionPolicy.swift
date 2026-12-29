import CoreGraphics
import Foundation

/// PHOTO camera of a template with `motion` rules: one eased affine move over the whole shot (rest at both ends, so a held
/// frame under a dissolve continues it). The picture moves; a Smart Fill plate behind it stays still. Every move is
/// certified: a filled frame stays covered, faces (without faces the main subject) stay inside the frame.
nonisolated enum MontageMotionPolicy {
    static let movements: Set<String> = ["pushIn", "pullOut", "panLeft", "panRight", "tiltUp", "tiltDown"]
    /// Room kept around a face box while the camera moves, as a share of its size (the box ends at the hairline).
    static let faceRoom = 0.3

    /// Share a move may take from each side of a subject without faces (one across the whole frame leaves no other move).
    static let subjectGive = 0.15

    /// What a moving camera must keep inside the frame, source pixels: faces with room around them, without faces the core
    /// of every protected region; always within what the resting composition shows.
    static func protected(_ composition: MontagePlan.Composition) -> [CGRect] {
        guard let width = composition.sourceWidth.map(Double.init), let height = composition.sourceHeight.map(Double.init),
              composition.baselineAffine.count == 6 else { return [] }
        let v = composition.baselineAffine, base = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 720).applying(base.inverted())
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let inside = visible.insetBy(dx: visible.width * 0.003, dy: visible.height * 0.003)
        let faces = composition.protectedRegions.filter { $0.kind == "face" }
        let regions = faces.isEmpty ? composition.protectedRegions : faces
        return regions.map { region in
            var box = CGRect(x: region.x * width, y: region.y * height, width: region.width * width, height: region.height * height)
            if region.kind == "face" { box = box.insetBy(dx: -box.width * faceRoom, dy: -box.height * faceRoom) }
            else { box = box.intersection(visible); box = box.isNull ? box : box.insetBy(dx: box.width * subjectGive, dy: box.height * subjectGive) }
            return box.intersection(inside)
        }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
    }

    /// The move of one PHOTO: the first of the rule's moves (rotated by the shot's place) that differs from the previous
    /// PHOTO's and is certified, at full strength, then weaker; without any the shot is static.
    static func camera(resolution: MontageCompositionPolicy.Resolution, frames: Int, rule: MontageTemplate.Motion,
                       previous: String?, index: Int, interest: CGRect? = nil, rationale: String) throws -> MontagePlan.Camera {
        guard let base = resolution.path else { throw MontageEngineError.invalid("Camera motion needs source dimensions") }
        let composition = resolution.composition
        func still() throws -> MontagePlan.Camera {
            try MajesticHoldPolicy.camera(base: base, composition: composition, protected: resolution.protected, frames: frames, rationale: rationale)
        }
        guard frames >= 12 else { return try still() }
        let width = Double(base.source.size.width), height = Double(base.source.size.height)
        let fill = composition.mode == "subjectSafeFill", resting = Double(hypot(base.baseline.a, base.baseline.b))
        // A filled frame rests a hair (about a pixel) larger, so that its edges never sit exactly on the frame's: the
        // coverage proof of a move needs that room.
        let s = resting * (fill ? 1.001 : 1), edge = fill ? 0.2 : 0
        let keep = protected(composition), faces = composition.protectedRegions.contains { $0.kind == "face" }
        let hull = keep.reduce(CGRect.null) { $0.union($1) }
        // Without a measured subject the move aims at the PHOTO's people or attention (`interest`, normalized), else at its centre.
        let aim = interest ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let focus = hull.isNull ? CGPoint(x: aim.midX * width, y: aim.midY * height) : CGPoint(x: hull.midX, y: hull.midY)
        let seconds = Double(frames) / 30
        func clamped(_ value: Double, _ range: ClosedRange<Double>) -> Double { min(range.upperBound, max(range.lowerBound, value)) }
        /// Offset of one axis: a covering picture never opens the frame edge, a narrower one stays centred.
        func placed(_ offset: Double, _ extent: Double, _ frame: Double) -> Double {
            extent >= frame ? min(-edge, max(frame - extent + edge, offset)) : (frame - extent) / 2
        }
        func affine(_ scale: Double, _ x: Double, _ y: Double) -> [Double] { [scale, 0, 0, scale, x, y] }
        let tx = placed(Double(base.baseline.tx) * s / resting, s * width, 1280), ty = placed(Double(base.baseline.ty) * s / resting, s * height, 720)
        let rest = affine(s, tx, ty)
        /// Endpoints of a move at `strength`; nil where the picture has no room for it.
        func endpoints(_ move: MontageTemplate.Motion.Move, _ strength: Double) -> [[Double]]? {
            switch move {
            case .push, .pull:
                let scale = s * (1 + clamped(rule.zoomPerSecond * seconds, rule.zoom) * strength)
                let from = CGPoint(x: s * focus.x + tx, y: s * focus.y + ty)
                // The subject drifts from its resting place towards the centre (a face to the upper part) while it grows.
                let to = CGPoint(x: from.x + (640 - from.x) * rule.centring, y: from.y + ((faces ? 420 : 360) - from.y) * rule.centring)
                let near = affine(scale, placed(to.x - scale * focus.x, scale * width, 1280), placed(to.y - scale * focus.y, scale * height, 720))
                return move == .push ? [rest, near] : [near, rest]
            case .across, .along:
                let horizontal = move == .across, frame = horizontal ? 1280.0 : 720.0, extent = horizontal ? width : height
                // A picture narrower than the frame has nothing to pan over.
                if horizontal, s * width < frame - 1e-6 { return nil }
                let distance = clamped(rule.shiftPerSecond * seconds, rule.shift) * strength * frame
                let scale = max(s, (frame + distance) / extent)
                guard scale <= s * (1 + rule.zoom.upperBound + rule.shift.upperBound) else { return nil }
                let limit = frame - scale * extent + edge
                let point = horizontal ? Double(focus.x) : Double(focus.y)
                let end = min(-edge, max(limit, frame / 2 - scale * point))
                // The camera arrives at the subject from the side with more room.
                let start = -end >= end - limit ? min(-edge, end + distance) : max(limit, end - distance)
                guard abs(start - end) >= distance * 0.6 else { return nil }
                let across = placed(tx - (scale - s) * Double(focus.x), scale * width, 1280)
                let along = placed(ty - (scale - s) * Double(focus.y), scale * height, 720)
                return horizontal ? [affine(scale, start, along), affine(scale, end, along)] : [affine(scale, across, start), affine(scale, across, end)]
            }
        }
        func name(_ e: [[Double]]) -> String {
            if e[1][0] > e[0][0] + 1e-9 { return "pushIn" }
            if e[1][0] < e[0][0] - 1e-9 { return "pullOut" }
            if abs(e[1][4] - e[0][4]) >= abs(e[1][5] - e[0][5]) { return e[1][4] < e[0][4] ? "panRight" : "panLeft" }
            return e[1][5] < e[0][5] ? "tiltUp" : "tiltDown"
        }
        let order = faces ? rule.people : rule.scenery
        var refused: [String] = []
        let moves = order.indices.map { order[($0 + index) % order.count] }
        for strength in [1, 0.7, 0.45] {
            for move in moves {
                guard let e = endpoints(move, strength) else { continue }
                let movement = name(e)
                guard movement != previous else { continue }
                // The move uses the whole PHOTO: the planned path knows only the resting crop.
                let path = CameraPath(itemID: base.itemID, layerOperationIndex: base.layerOperationIndex, source: base.source, viewport: base.viewport, activeFrames: base.activeFrames,
                    sourceRect: CGRect(x: 0, y: 0, width: width, height: height), baseline: base.baseline, steps: [], affineEndpoints: e,
                    validDomain: base.source.validDomain)
                let proof = CoverageSolver.certify(path: path, requireCoverage: fill, protectedRegions: keep)
                guard proof.status == .certified || proof.status == .notRequired else { refused.append("\(movement) ×\(strength): \(proof.detail)"); continue }
                return try MajesticHoldPolicy.descriptor(path: path, frames: frames, movement: movement, proof: proof,
                    rationale: "Template motion \(movement) ×\(strength) to the \(hull.isNull ? (interest == nil ? "centre" : "people or attention") : faces ? "faces" : "main subject"). " + rationale)
            }
        }
        return try MajesticHoldPolicy.camera(base: base, composition: composition, protected: resolution.protected, frames: frames,
            rationale: "No certified move (\(refused.joined(separator: "; "))). " + rationale)
    }
}
