import Foundation
import CoreGraphics

/// Directed-rounded intervals. Subdivision refines a proof, never changes an authored path.
nonisolated struct GeometryInterval {
    let low: Double
    let high: Double
    init(_ a: Double, _ b: Double? = nil) { low = min(a,b ?? a); high = max(a,b ?? a) }
    static func rounded(_ a: Double, _ b: Double) -> Self { .init(a.nextDown,b.nextUp) }
    static func + (a: Self, b: Self) -> Self { .rounded(a.low+b.low,a.high+b.high) }
    static prefix func - (a: Self) -> Self { .init(-a.high,-a.low) }
    static func - (a: Self, b: Self) -> Self { a + (-b) }
    static func * (a: Self, b: Self) -> Self {
        let p = [a.low*b.low,a.low*b.high,a.high*b.low,a.high*b.high]
        return .rounded(p.min()!,p.max()!)
    }
    static func / (a: Self, b: Self) -> Self {
        guard b.low > 0 else { return .init(-.infinity,.infinity) }
        return a * .rounded(1/b.high,1/b.low)
    }
    var sine: Self {
        guard low.isFinite, high.isFinite, high-low < 2*Double.pi else { return .init(-1,1) }
        var lo = min(sin(low),sin(high)), hi = max(sin(low),sin(high))
        if ceil((low-Double.pi/2)/(2*Double.pi)) <= floor((high-Double.pi/2)/(2*Double.pi)) { hi = 1 }
        if ceil((low+Double.pi/2)/(2*Double.pi)) <= floor((high+Double.pi/2)/(2*Double.pi)) { lo = -1 }
        return .rounded(lo,hi)
    }
    var cosine: Self { (self + .init(Double.pi/2)).sine }
}

nonisolated enum CoverageSolver {
    /// Interval proof of the actual authoritative affine path, including one scale pulse.
    /// Bounds the product rather than checking a discrete collection of rendered frames.
    private static func affineProof(_ path:CameraPath,from a:Double,to b:Double,viewport:CGRect,
                                    requireCoverage:Bool,protectedRegions:[CGRect],margin:Double,tolerance:Double) -> Bool {
        guard path.steps.isEmpty else { return false }
        var base = path; base.scaleAccent = nil
        guard let x = try? base.evaluate(at:a).sourceToOutput, let y = try? base.evaluate(at:b).sourceToOutput else { return false }
        var m = zip([x.a,x.b,x.c,x.d,x.tx,x.ty],[y.a,y.b,y.c,y.d,y.tx,y.ty]).map { GeometryInterval.rounded(min($0,$1),max($0,$1)) }
        if let accent = path.scaleAccent {
            let lo = a*30-Double(path.activeFrames.start), hi = b*30-Double(path.activeFrames.start)
            var samples = [accent.scale(at:lo),accent.scale(at:hi)]
            for frame in [accent.startFrame,accent.peakFrame,accent.endFrame] where Double(frame) >= lo && Double(frame) <= hi { samples.append(accent.scale(at:Double(frame))) }
            let q = GeometryInterval.rounded(samples.min()!,samples.max()!)
            let ax = GeometryInterval(Double(path.viewport.minX)+accent.anchorX*Double(path.viewport.width))
            let ay = GeometryInterval(Double(path.viewport.minY)+accent.anchorY*Double(path.viewport.height))
            m = [m[0]*q,m[1]*q,m[2]*q,m[3]*q,m[4]*q+ax*(GeometryInterval(1)-q),m[5]*q+ay*(GeometryInterval(1)-q)]
        }
        func pointBounds(_ p:CGPoint) -> (GeometryInterval,GeometryInterval) {
            let u = p.applying(x),v = p.applying(y)
            var ox = GeometryInterval.rounded(min(u.x,v.x),max(u.x,v.x))
            var oy = GeometryInterval.rounded(min(u.y,v.y),max(u.y,v.y))
            if let accent = path.scaleAccent {
                let lo = a*30-Double(path.activeFrames.start),hi = b*30-Double(path.activeFrames.start)
                var qs = [accent.scale(at:lo),accent.scale(at:hi)]
                for f in [accent.startFrame,accent.peakFrame,accent.endFrame] where Double(f) >= lo && Double(f) <= hi { qs.append(accent.scale(at:Double(f))) }
                let q = GeometryInterval.rounded(qs.min()!,qs.max()!)
                let ax = GeometryInterval(Double(path.viewport.minX)+accent.anchorX*Double(path.viewport.width))
                let ay = GeometryInterval(Double(path.viewport.minY)+accent.anchorY*Double(path.viewport.height))
                ox = ax+(ox-ax)*q;oy = ay+(oy-ay)*q
            }
            return (ox,oy)
        }
        let axisAligned = x.b == 0 && x.c == 0 && y.b == 0 && y.c == 0 && min(x.a,x.d,y.a,y.d) > 0
        let rectangleDomain = path.validDomain.vertices.count == 4 && path.sourceRect.geometryCorners.allSatisfy { path.validDomain.vertices.contains($0) }
        if requireCoverage && axisAligned && rectangleDomain {
            let inner = path.sourceRect.insetBy(dx:margin,dy:margin)
            guard inner.geometryFinitePositive else { return false }
            let lo = pointBounds(CGPoint(x:inner.minX,y:inner.minY))
            let hi = pointBounds(CGPoint(x:inner.maxX,y:inner.maxY))
            if lo.0.high > Double(viewport.minX)+tolerance || lo.1.high > Double(viewport.minY)+tolerance ||
                hi.0.low < Double(viewport.maxX)-tolerance || hi.1.low < Double(viewport.maxY)-tolerance { return false }
        } else if requireCoverage {
            let determinant = m[0]*m[3]-m[1]*m[2]
            guard determinant.low > 0 else { return false }
            for p in viewport.geometryCorners {
                let dx = GeometryInterval(Double(p.x))-m[4], dy = GeometryInterval(Double(p.y))-m[5]
                let sx = (m[3]*dx-m[2]*dy)/determinant
                let sy = ((-m[1])*dx+m[0]*dy)/determinant
                for i in path.validDomain.vertices.indices {
                    let u = path.validDomain.vertices[i],v = path.validDomain.vertices[(i+1)%path.validDomain.vertices.count]
                    let ex = Double(v.x-u.x),ey = Double(v.y-u.y)
                    let cross = GeometryInterval(ex)*(sy-GeometryInterval(Double(u.y)))-GeometryInterval(ey)*(sx-GeometryInterval(Double(u.x)))
                    if !cross.low.isFinite || cross.low < (margin-tolerance)*hypot(ex,ey) { return false }
                }
            }
        }
        for r in protectedRegions { for p in r.geometryCorners {
            let (ox,oy) = pointBounds(p)
            if !ox.low.isFinite || !ox.high.isFinite || !oy.low.isFinite || !oy.high.isFinite ||
                ox.low < Double(path.viewport.minX)-tolerance || ox.high > Double(path.viewport.maxX)+tolerance ||
                oy.low < Double(path.viewport.minY)-tolerance || oy.high > Double(path.viewport.maxY)+tolerance { return false }
        } }
        return true
    }

    /// Finite convex source coverage, optionally also all supplied protected boxes.
    /// Source margin is expressed in source pixels; not an output-size percentage.
    static func certify(path: CameraPath, filterSupport: Double = 0,
                        requireCoverage: Bool = true, protectedRegions: [CGRect] = [],
                        viewport: CGRect? = nil,
                        maxDepth: Int = 12, maxIntervals: Int = 4096) -> CoverageCertificate {
        let proofViewport = viewport ?? path.viewport
        let domainSignature = geometrySignature(path.validDomain.vertices.flatMap { [Double($0.x),Double($0.y)] })
        func result(_ status: CoverageCertificate.Status, _ count: Int, _ witness: Double?, _ detail: String) -> CoverageCertificate {
            .init(status: status, interval: path.interval, checkedIntervals: count, witnessTime: witness,
                  filterSupport: filterSupport, viewport:proofViewport, domainSignature: domainSignature, pathSignature: path.signature, detail: detail)
        }
        guard filterSupport.isFinite, filterSupport >= 0, maxDepth >= 0, maxDepth <= 12, maxIntervals > 0, maxIntervals <= 4096,
              path.steps.count <= 128, path.validDomain.vertices.count <= 64,
              path.scaleAccent.map({ $0.isValid(frameCount:Int(path.activeFrames.end-path.activeFrames.start)) }) ?? true,
              proofViewport.geometryFinitePositive, path.validDomain.isValid, protectedRegions.allSatisfy(\.geometryFinitePositive) else {
            return result(.uncertain,0,nil,"Invalid proof domain, margin or budget")
        }
        if !requireCoverage && protectedRegions.isEmpty { return result(.notRequired,0,nil,"Intentional fit; source coverage not requested") }
        if requireCoverage && !path.source.isOpaque { return result(.uncertain,0,nil,"Source alpha/holes cannot be certified by a convex domain") }
        var stack: [(Double,Double,Int)] = [(path.interval.lowerBound,path.interval.upperBound,0)]
        var count = 0
        let tolerance = 1e-9 // source/output pixels, numerical tolerance only
        while let (a,b,depth) = stack.popLast() {
            count += 1
            if count > maxIntervals { return result(.uncertain,count-1,nil,"Interval proof budget exhausted") }
            for t in [a,(a+b)/2,b] {
                guard let frame = try? path.evaluate(at: t) else { return result(.rejected,count,t,"Nonfinite/singular transform") }
                let proofFrame = GeometryFrame(sourceToOutput:frame.sourceToOutput,clip:proofViewport,validSourceDomain:frame.validSourceDomain)
                if requireCoverage && !covers(frame: proofFrame, margin: filterSupport) {
                    return result(.rejected,count,t,"Inverse viewport corner lies outside finite source domain")
                }
                if protectedRegions.contains(where: { r in
                    r.geometryCorners.contains { p in
                        let q = p.applying(frame.sourceToOutput)
                        return q.x < path.viewport.minX-tolerance || q.x > path.viewport.maxX+tolerance ||
                            q.y < path.viewport.minY-tolerance || q.y > path.viewport.maxY+tolerance
                    }
                }) { return result(.rejected,count,t,"Protected region leaves viewport") }
            }
            if path.affineEndpoints != nil {
                if !affineProof(path,from:a,to:b,viewport:proofViewport,requireCoverage:requireCoverage,protectedRegions:protectedRegions,margin:filterSupport,tolerance:tolerance) {
                    guard depth < maxDepth, a < b else { return result(.uncertain,count,nil,"Affine/accent continuous bound unresolved") }
                    let mid = (a+b)/2
                    stack.append((mid,b,depth+1)); stack.append((a,mid,depth+1))
                }
                continue
            }
            let bounds = stepBounds(path, from: a, to: b)
            var proved = true
            if requireCoverage {
                for corner in proofViewport.geometryCorners {
                    let q = corner.applying(path.baseline.inverted())
                    var x = GeometryInterval(Double(q.x)), y = GeometryInterval(Double(q.y))
                    for p in bounds.reversed() {
                        let ax = p.anchorX, ay = p.anchorY
                        let dx = x-ax-p.x, dy = y-ay-p.y
                        x = (p.angle.cosine*dx+p.angle.sine*dy)/p.scale+ax
                        y = ((-p.angle.sine)*dx+p.angle.cosine*dy)/p.scale+ay
                    }
                    for i in path.validDomain.vertices.indices {
                        let p = path.validDomain.vertices[i], q = path.validDomain.vertices[(i+1)%path.validDomain.vertices.count]
                        let dx = Double(q.x-p.x), dy = Double(q.y-p.y)
                        let cross = GeometryInterval(dx)*(y-GeometryInterval(Double(p.y)))-GeometryInterval(dy)*(x-GeometryInterval(Double(p.x)))
                        if !cross.low.isFinite || cross.low < (filterSupport-tolerance)*hypot(dx,dy) { proved = false }
                    }
                }
            }
            for region in protectedRegions {
                for corner in region.geometryCorners {
                    var x = GeometryInterval(Double(corner.x)), y = GeometryInterval(Double(corner.y))
                    for p in bounds {
                        let ax = p.anchorX, ay = p.anchorY
                        let dx = (x-ax)*p.scale, dy = (y-ay)*p.scale
                        x = p.angle.cosine*dx-p.angle.sine*dy+ax+p.x
                        y = p.angle.sine*dx+p.angle.cosine*dy+ay+p.y
                    }
                    let m = path.baseline
                    let ox = GeometryInterval(Double(m.a))*x+GeometryInterval(Double(m.c))*y+GeometryInterval(Double(m.tx))
                    let oy = GeometryInterval(Double(m.b))*x+GeometryInterval(Double(m.d))*y+GeometryInterval(Double(m.ty))
                    if !ox.low.isFinite || !ox.high.isFinite || !oy.low.isFinite || !oy.high.isFinite ||
                        ox.low < Double(path.viewport.minX)-tolerance || ox.high > Double(path.viewport.maxX)+tolerance ||
                        oy.low < Double(path.viewport.minY)-tolerance || oy.high > Double(path.viewport.maxY)+tolerance { proved = false }
                }
            }
            if !proved {
                guard depth < maxDepth, a < b else { return result(.uncertain,count,nil,"Continuous bound unresolved at maximum subdivision depth") }
                let mid = (a+b)/2
                stack.append((mid,b,depth+1)); stack.append((a,mid,depth+1))
            }
        }
        return result(.certified,count,nil,requireCoverage ? "Continuous finite-domain containment certified" : "Protected boxes certified; intentional fit coverage not requested")
    }

    static func covers(frame: GeometryFrame, margin: Double = 0) -> Bool {
        let m = frame.sourceToOutput
        guard [m.a,m.b,m.c,m.d,m.tx,m.ty].allSatisfy(\.isFinite), m.a*m.d-m.b*m.c > 0 else { return false }
        return frame.clip.geometryCorners.allSatisfy { frame.validSourceDomain.contains($0.applying(m.inverted()),margin: margin) }
    }

    /// Conservative continuous bound on the smallest CONSTANT viewport-centred reserve.
    /// In source half-plane coordinates inverse(c + ray/k) = inverse(c) + L(ray)/k.
    /// Directed-rounded interval bounds preserve this inequality over every time slice.
    /// nil means that scaling about the canvas centre cannot be proven sufficient.
    static func overscanBound(path: CameraPath, filterSupport: Double = 0) -> Double? {
        guard path.source.isOpaque, path.validDomain.isValid else { return nil }
        let center = CGPoint(x:path.viewport.midX,y:path.viewport.midY)
        var reserve = 1.0
        for bounds in partition(path) {
            let q = inverse(center,path:path,bounds:bounds)
            for corner in path.viewport.geometryCorners {
                // A direction uses the inverse linear map only, without translations.
                let m = path.baseline.inverted()
                let dx = corner.x-center.x, dy = corner.y-center.y
                var x = GeometryInterval(Double(m.a*dx+m.c*dy))
                var y = GeometryInterval(Double(m.b*dx+m.d*dy))
                for p in bounds.reversed() {
                    let xx = (p.angle.cosine*x+p.angle.sine*y)/p.scale
                    y = ((-p.angle.sine)*x+p.angle.cosine*y)/p.scale
                    x = xx
                }
                for i in path.validDomain.vertices.indices {
                    let a = path.validDomain.vertices[i], b = path.validDomain.vertices[(i+1)%path.validDomain.vertices.count]
                    let ex = GeometryInterval(Double(b.x-a.x)), ey = GeometryInterval(Double(b.y-a.y))
                    let distance = ex*(q.1 - .init(Double(a.y))) - ey*(q.0 - .init(Double(a.x)))
                        - .init(filterSupport*hypot(b.x-a.x,b.y-a.y))
                    let ray = ex*y-ey*x
                    guard distance.low.isFinite, distance.low > 0, ray.low.isFinite else { return nil }
                    reserve = max(reserve,(-ray.low/distance.low).nextUp)
                }
            }
        }
        // One output pixel guard for affine sampling and outward proof rounding.
        return reserve * (1 + 2/min(path.viewport.width,path.viewport.height))
    }

    /// Continuous forward envelope, including internal roll/shake extrema and time jumps.
    /// Used only for the fitted foreground; the background has its own independent fill.
    static func foregroundContainmentScale(path: CameraPath) -> Double {
        var ratio = 1.0
        for bounds in partition(path) {
            for corner in path.sourceRect.geometryCorners {
                var x = GeometryInterval(Double(corner.x)), y = GeometryInterval(Double(corner.y))
                for p in bounds {
                    let dx = (x-p.anchorX)*p.scale, dy = (y-p.anchorY)*p.scale
                    x = p.angle.cosine*dx-p.angle.sine*dy+p.anchorX+p.x
                    y = p.angle.sine*dx+p.angle.cosine*dy+p.anchorY+p.y
                }
                let m = path.baseline, v = path.viewport
                let ox = GeometryInterval(Double(m.a))*x + GeometryInterval(Double(m.c))*y + .init(Double(m.tx-v.midX))
                let oy = GeometryInterval(Double(m.b))*x + GeometryInterval(Double(m.d))*y + .init(Double(m.ty-v.midY))
                ratio = min(ratio,Double(v.width)/2/max(abs(ox.low),abs(ox.high)),
                            Double(v.height)/2/max(abs(oy.low),abs(oy.high)))
            }
        }
        return ratio.isFinite && ratio > 0 ? ratio*0.995 : 0.001
    }

    private static func partition(_ path: CameraPath) -> [[Bounds]] {
        let count = path.steps.isEmpty ? 1 : 128
        let a = path.interval.lowerBound, span = path.interval.upperBound-a
        return (0..<count).map { i in
            stepBounds(path,from:a+span*Double(i)/Double(count),to:i == count-1 ? path.interval.upperBound : a+span*Double(i+1)/Double(count))
        }
    }

    private static func inverse(_ point: CGPoint, path: CameraPath, bounds: [Bounds]) -> (GeometryInterval,GeometryInterval) {
        let q = point.applying(path.baseline.inverted())
        var x = GeometryInterval(Double(q.x)), y = GeometryInterval(Double(q.y))
        for p in bounds.reversed() {
            let dx = x-p.anchorX-p.x, dy = y-p.anchorY-p.y
            x = (p.angle.cosine*dx+p.angle.sine*dy)/p.scale+p.anchorX
            y = ((-p.angle.sine)*dx+p.angle.cosine*dy)/p.scale+p.anchorY
        }
        return (x,y)
    }

    private struct Bounds {
        var scale = GeometryInterval(1), angle = GeometryInterval(0), x = GeometryInterval(0), y = GeometryInterval(0)
        var anchorX = GeometryInterval(0), anchorY = GeometryInterval(0)
    }
    private static func stepBounds(_ path: CameraPath, from a: Double, to b: Double) -> [Bounds] {
        var result: [Bounds] = []
        for step in path.steps {
            let op = step.operation
            let ca = try! path.clock(at: a), cb = try! path.clock(at: b)
            let t = GeometryInterval(path.progress(at:ca),path.progress(at:cb))
            var p = Bounds()
            p.anchorX = .init(Double(step.anchor.x)); p.anchorY = .init(Double(step.anchor.y))
            let w = Double(path.sourceRect.width), h = Double(path.sourceRect.height)
            switch op.name {
            case "zoom":
                p.scale = .init(op.values[0]) + .init(op.values[1]-op.values[0])*t
            case "pan_left", "pan_right", "pan_up", "pan_down":
                p.scale = .init(1.15)
                let d = (t - .init(0.5)) * .init(op.values[0])
                if op.name == "pan_left" { p.x = d * .init(-w) }
                if op.name == "pan_right" { p.x = d * .init(w) }
                if op.name == "pan_up" { p.y = d * .init(h) }
                if op.name == "pan_down" { p.y = d * .init(-h) }
            default: break
            }
            result.append(p)
        }
        return result
    }
}
