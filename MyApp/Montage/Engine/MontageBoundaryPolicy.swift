import Foundation
import CryptoKit

/// Measured output-space images, never text similarity. All coordinates are bottom-left.
nonisolated struct MontageBoundaryEvidence: Codable, Equatable, Sendable {
    struct Frame: Codable, Equatable, Sendable {
        let screenFrame: Int
        let sourcePTS: MontageEvidence.VideoTrimEvidence.Frame?
        var image: String
        var sha256: String
        let brightness: Double
        let contrast: Double
        let saturation: Double
        let warmth: Double
        let spatialRGB: [Double] // 8x4 RGB grid of the composed source-sRGB image
        var regions: [MontageEvidence.Region] // fresh Vision faces/people/attention
        var sourceRegions: [MontageEvidence.Region]? = nil // fresh full-source faces/people, before crop
        var sourceFingerprint: String? = nil
        let horizonAngle: Double?
    }
    struct Motion: Codable, Equatable, Sendable {
        let dx: Double // normalized output displacement per second
        let dy: Double
        let confidence: Double
        let kind: String // image registration; does not claim physical camera/object identity
        let residual: Double
        var radial: Double? = nil // optional logarithmic image scale velocity, per second
    }
    let revision: String
    let dependency: String
    let fromOccurrence: Int
    let toOccurrence: Int
    let outgoing: [Frame]
    let incoming: [Frame]
    let outgoingMotion: Motion?
    let incomingMotion: Motion?
    let featureDistance: Double? // saved full-source feature prints
    let limitations: [String]
    var analysisContext: String? = nil
    var cinematicData: CinematicMontageEvidence.Boundary? = nil
}

nonisolated struct MontageBoundaryDecision: Codable, Equatable, Sendable {
    enum Family: String, Codable, Sendable { case hardCut = "Hard Cut", dissolve = "Dissolve", match = "Match-oriented Cut" }
    struct Candidate: Codable, Equatable, Sendable {
        let family: Family
        let allowed: Bool
        let score: Double
        let reasons: [String]
    }
    let revision: String
    let evidence: MontageBoundaryEvidence?
    let continuity: Double
    let expressiveContrast: Double
    let compositionAlignment: Double
    let motionAgreement: Double
    let candidates: [Candidate]
    let selected: Family
    let direction: MontageEvidence.Point?
    let windowStartFrame: Int
    let windowEndFrame: Int // exclusive; same timeline, no overlap
    let geometrySafe: Bool
    let timingSafe: Bool
    let checks: [String]
    let kernel: String
    let parameters: [String:Double]
}

nonisolated enum MontageBoundaryPolicy {
    static let revision = "boundary-2-prepared-source"
    /// Excludes transitions: analysis is reusable across preference/policy replay, but never across geometry/trim/color changes.
    static func dependency(_ a: MontagePlan.Shot, _ b: MontagePlan.Shot, snapshot: String) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func bytes(_ s: MontagePlan.Shot) -> Data {
            var c = s
            c.transition = .init(technique:"cut",frames:0,curve:"linear",fromOccurrence:nil,rationale:"")
            c.rendererRequirements = []
            return (try? encoder.encode(c)) ?? Data()
        }
        return SHA256.hash(data: Data((revision+snapshot).utf8)+bytes(a)+bytes(b)).map { String(format:"%02x",$0) }.joined()
    }
    static func valid(_ e: MontageBoundaryEvidence, a: MontagePlan.Shot, b: MontagePlan.Shot, snapshot: String) -> Bool {
        guard e.revision == revision, e.dependency == dependency(a,b,snapshot:snapshot),
              e.fromOccurrence == a.occurrence, e.toOccurrence == b.occurrence,
              e.outgoing.count >= 2, e.incoming.count >= 2,
              e.outgoing.last?.screenFrame == a.endFrame-a.startFrame-1, e.incoming.first?.screenFrame == 0 else { return false }
        for (shot, frames) in [(a,e.outgoing),(b,e.incoming)] {
            guard frames.map(\.screenFrame) == frames.map(\.screenFrame).sorted(), Set(frames.map(\.screenFrame)).count == frames.count else { return false }
            for f in frames {
                guard (0..<(shot.endFrame-shot.startFrame)).contains(f.screenFrame), f.sha256.count == 64,
                      !f.image.isEmpty, f.spatialRGB.count == 96,
                      ([f.brightness,f.contrast,f.saturation,f.warmth]+f.spatialRGB).allSatisfy(\.isFinite),
                      f.spatialRGB.allSatisfy({ (0...1).contains($0) }),
                      f.regions.allSatisfy({ $0.rect.geometryUnitBox }), f.horizonAngle.map(\.isFinite) ?? true else { return false }
                if let t = shot.trim {
                    guard let pts = f.sourcePTS, pts.timescale > 0, pts.pts >= t.sourceStart, pts.pts < t.sourceEnd else { return false }
                } else if f.sourcePTS != nil { return false }
            }
        }
        return e.featureDistance.map { $0.isFinite && $0 >= 0 } ?? true
    }
}

nonisolated enum MontageTransitionPolicy {
    /// Whether a VIDEO shot may go on playing for `joints.dissolveFrames` after its Trim (`Joints.continuesVideo`): the Trim
    /// policy accepts a longer candidate of the same Event that holds the Trim and those frames. The Trim itself stays.
    static func continuing(library: [String: MontageEvidence.Media], rules: MontageTemplate) -> (MontagePlan.Shot) -> Bool {
        { shot in
            guard rules.joints.continuesVideo, let trim = shot.trim, let media = library[shot.selection.mediaID] else { return false }
            let tail = Double(rules.joints.dissolveFrames) / 30 * shot.playbackRate
            guard let longer = try? MontageVideoTrimPolicy.choose(shot.selection, media: media, seconds: trim.sourceEnd - trim.sourceStart + tail + 0.1) else { return false }
            return longer.audit?.candidates.contains {
                $0.accepted && $0.sourceStart <= trim.sourceStart + 1e-6 && $0.sourceEnd >= trim.sourceEnd + tail - 1e-6
            } ?? false
        }
    }
    /// Joint into `b`: the film's first shot cuts; every other joint is the FilmArcTiming joint (cut or dissolve frames).
    static func choose(previous a: MontagePlan.Shot?, current b: MontagePlan.Shot, scene: MontageDirection.Scene,
                       snapshot: String, evidence: [MontageBoundaryEvidence], filmJoint: Int, continues: Bool = false) -> MontagePlan.Transition {
        if continues, let a, a.selection.kind == "VIDEO" {
            var joint = choose(previous:a,current:b,scene:scene,snapshot:snapshot,evidence:evidence,filmJoint:filmJoint)
            if joint.frames > 0 { joint.outgoingFrames = joint.frames }
            return joint
        }
        guard let a else { return .init(technique:"cut",frames:0,curve:"linear",fromOccurrence:nil,rationale:"First occurrence") }
        return CinematicFlowPolicy.transition(previous:a,current:b,scene:scene,snapshot:snapshot,evidence:evidence,filmJoint:filmJoint)
    }
}

nonisolated extension MontageCompatibilityPolicy {
    struct PairAssessment {
        let continuity: Double
        let contrast: Double
        let alignment: Double
    }
    static func assess(_ e: MontageBoundaryEvidence?, outgoingColor: MontagePlan.Color? = nil, incomingColor: MontagePlan.Color? = nil) -> PairAssessment {
        var continuity = 0.0, contrast = 0.0, alignment = 0.0
        if let e, let x = e.outgoing.last, let y = e.incoming.first {
            let grid = zip(x.spatialRGB,y.spatialRGB).map { abs($0-$1) }.reduce(0,+)/96
            // Exposure projection is a bounded appearance proxy, not a skin-aware Renderer simulation.
            func projected(_ value: Double, _ grade: MontagePlan.Color?) -> Double {
                pow(min(1,pow(max(0,value),2.2)*pow(2,grade?.exposureEV ?? 0)),1/2.2)
            }
            let light = abs(projected(x.brightness,outgoingColor)-projected(y.brightness,incomingColor))
            let warmth = abs((x.warmth+(outgoingColor?.warmth ?? 0))-(y.warmth+(incomingColor?.warmth ?? 0)))
            let saturation = abs(x.saturation*(outgoingColor?.saturation ?? 1)-y.saturation*(incomingColor?.saturation ?? 1))
            let chroma = warmth*0.5+saturation*0.5
            continuity = max(0,1-(grid*1.5+light+chroma)/2)
            contrast = min(1,grid+light+abs(x.contrast-y.contrast)+chroma)
            // One-to-one same-kind region correspondence, size and position; no captions.
            var used = Set<Int>(), fits: [Double] = []
            for r in x.regions where r.kind != "attention" {
                let choices = y.regions.enumerated().filter { $0.element.kind == r.kind && !used.contains($0.offset) }
                if let best = choices.map({ pair -> (Int,Double) in
                    let s = pair.element
                    let position = hypot(r.x+r.width/2-s.x-s.width/2,r.y+r.height/2-s.y-s.height/2)
                    let scale = abs(log(max(0.0001,r.width*r.height)/max(0.0001,s.width*s.height)))
                    return (pair.offset,max(0,1-position*3-scale*0.35))
                }).max(by: { $0.1 < $1.1 }) { used.insert(best.0); fits.append(best.1) }
            }
            alignment = fits.isEmpty ? 0 : fits.reduce(0,+)/Double(max(x.regions.filter { $0.kind != "attention" }.count,y.regions.filter { $0.kind != "attention" }.count))
        }
        return .init(continuity:continuity,contrast:contrast,alignment:alignment)
    }
    /// The source->output affine is convex interpolation with a common smoothstep.
    /// For a fixed source box, endpoint corner containment therefore bounds the whole interval.
    /// VIDEO is always full-source contain; sampled detections never authorize a VIDEO crop.
    static func geometrySafe(_ e: MontageBoundaryEvidence, a: MontagePlan.Shot, b: MontagePlan.Shot) -> Bool {
        for (shot,frames) in [(a,e.outgoing),(b,e.incoming)] {
            guard let width = shot.composition.sourceWidth, let height = shot.composition.sourceHeight,
                  shot.camera.affineEndpoints.count == 2 else { return false }
            for f in frames {
                guard let regions = f.sourceRegions else { return false }
                for r in regions {
                    for v in shot.camera.affineEndpoints {
                        guard v.count == 6 else { return false }
                        for x in [r.x,r.x+r.width] { for y in [r.y,r.y+r.height] {
                            let px = x*Double(width), py = y*Double(height)
                            let qx = v[0]*px+v[2]*py+v[4], qy = v[1]*px+v[3]*py+v[5]
                            if qx < -0.001 || qy < -0.001 || qx > 1280.001 || qy > 720.001 { return false }
                        } }
                    }
                }
            }
            if shot.trim != nil {
                // GeometryPlanner may label an exact-aspect full-source fit subjectSafeFill.
                // Test physical coverage rather than rejecting that harmless mode label.
                for v in shot.camera.affineEndpoints {
                    guard v.count == 6 else { return false }
                    for px in [0.0,Double(width)] { for py in [0.0,Double(height)] {
                        let x = v[0]*px+v[2]*py+v[4], y = v[1]*px+v[3]*py+v[5]
                        if min(x,y,1280-x,720-y) < -0.001 { return false }
                    } }
                }
            }
        }
        return true
    }
}
