import Foundation
import CoreGraphics

/// Bounded robust image velocity on the sharp foreground, excluding Smart Fill.
/// Local subpixel patch matches fit translation + radial image flow. No physical
/// camera/object identity is inferred. Two consecutive intervals must agree.
nonisolated enum CinematicMotionRegistration {
    struct Fit { let x: Double; let y: Double; let radial: Double; let residual: Double; let support: Double }
    struct Match { let x: Double; let y: Double; let u: Double; let v: Double; let error: Double }
    static func median(_ values: [Double]) -> Double { let v = values.sorted(); return v[v.count/2] }
    static func fit(_ points: [Match]) -> Fit? {
        guard points.count >= 8 else { return nil }
        func solve(_ p: [Match]) -> Fit? {
            let n = Double(p.count)
            let x = p.map(\.x).reduce(0,+)/n, y = p.map(\.y).reduce(0,+)/n
            let u = p.map(\.u).reduce(0,+)/n, v = p.map(\.v).reduce(0,+)/n
            let denominator = p.reduce(0) { $0+pow($1.x-x,2)+pow($1.y-y,2) }
            guard denominator > 1e-6 else { return nil }
            let radial = p.reduce(0) { $0+($1.x-x)*($1.u-u)+($1.y-y)*($1.v-v) }/denominator
            let tx = u-radial*x, ty = v-radial*y
            let residual = p.map { hypot($0.u-tx-radial*$0.x,$0.v-ty-radial*$0.y) }.reduce(0,+)/n
            return .init(x:tx,y:ty,radial:radial,residual:residual,support:n/Double(points.count))
        }
        guard let first = solve(points) else { return nil }
        let errors = points.map { hypot($0.u-first.x-first.radial*$0.x,$0.v-first.y-first.radial*$0.y) }
        let limit = max(0.006,median(errors)*2.5)
        let kept = zip(points,errors).filter { $0.1 <= limit }.map(\.0)
        guard kept.count >= 8, kept.count*2 >= points.count else { return nil }
        return solve(kept)
    }
    static func interval(_ a: MontageBoundaryAnalyzer.Sample, _ b: MontageBoundaryAnalyzer.Sample, foreground: CGRect) -> Fit? {
        let dt = Double(b.frame.screenFrame-a.frame.screenFrame)/30
        return interval(a.pixels, b.pixels, seconds: dt, foreground: foreground)
    }
    /// Same registration with a native source clock for montage-side candidate evidence.
    static func interval(_ a: [Double], _ b: [Double], seconds dt: Double, foreground: CGRect) -> Fit? {
        guard dt > 0, a.count == 14400, b.count == 14400 else { return nil }
        let rect = foreground.intersection(CGRect(x:0,y:0,width:160,height:90)).insetBy(dx:11,dy:11)
        guard rect.width >= 6,rect.height >= 12 else { return nil }
        var matches: [Match] = []
        for row in 0..<6 { for column in 0..<5 {
            let x = Int(rect.minX+rect.width*Double(column)/4), y = Int(rect.minY+rect.height*Double(row)/5)
            var values: [Double] = []
            for py in stride(from:-4,through:4,by:2) { for px in stride(from:-4,through:4,by:2) { values.append(a[(y+py)*160+x+px]) } }
            let mean = values.reduce(0,+)/Double(values.count)
            guard values.reduce(0,{ $0+pow($1-mean,2) })/Double(values.count) > 0.0002 else { continue }
            func error(_ dx: Int, _ dy: Int) -> Double {
                var sum = 0.0, n = 0
                for py in stride(from:-4,through:4,by:2) { for px in stride(from:-4,through:4,by:2) {
                    sum += abs(a[(y+py)*160+x+px]-b[(y+py+dy)*160+x+px+dx]); n += 1
                } }
                return sum/Double(n)
            }
            var scored: [(Int,Int,Double)] = []
            for dy in -6...6 { for dx in -6...6 { scored.append((dx,dy,error(dx,dy))) } }
            scored.sort { $0.2 < $1.2 }
            let best = scored[0]
            guard abs(best.0) < 6,abs(best.1) < 6,best.2 < 0.06 else { continue }
            let competitor = scored.first { abs($0.0-best.0)+abs($0.1-best.1) > 2 }!.2
            guard competitor-best.2 > max(0.002,best.2*0.12) else { continue }
            func subpixel(_ left: Double, _ center: Double, _ right: Double) -> Double {
                let denominator = left-2*center+right
                return denominator > 1e-8 ? min(0.5,max(-0.5,0.5*(left-right)/denominator)):0
            }
            let dx = Double(best.0)+subpixel(error(best.0-1,best.1),best.2,error(best.0+1,best.1))
            let dy = Double(best.1)+subpixel(error(best.0,best.1-1),best.2,error(best.0,best.1+1))
            matches.append(.init(x:Double(x)/160-0.5,y:0.5-Double(y)/90,u:dx/160/dt,v:-dy/90/dt,error:best.2))
        } }
        return fit(matches)
    }
    static func measure(_ samples: [MontageBoundaryAnalyzer.Sample], foreground: CGRect) -> MontageBoundaryEvidence.Motion? {
        guard samples.count >= 3, let a = interval(samples[0],samples[1],foreground:foreground),
              let b = interval(samples[1],samples[2],foreground:foreground),a.residual < 0.025,b.residual < 0.025 else { return nil }
        let p = CinematicFlowPolicy.VisualMotion(x:a.x,y:a.y,radial:a.radial)
        let q = CinematicFlowPolicy.VisualMotion(x:b.x,y:b.y,radial:b.radial)
        let agreement = CinematicFlowPolicy.motionAgreement(p,q)
        guard max(p.speed,q.speed) < 0.006 || agreement.agreement > 0.55 else { return nil }
        let confidence = min(a.support,b.support)*max(0,1-max(a.residual,b.residual)/0.05)
        guard confidence >= 0.6 else { return nil }
        return .init(dx:(a.x+b.x)/2,dy:(a.y+b.y)/2,confidence:confidence,
            kind:"repeated sharp-foreground subpixel translation/radial registration; image flow only",
            residual:max(a.residual,b.residual),radial:(a.radial+b.radial)/2)
    }
}
