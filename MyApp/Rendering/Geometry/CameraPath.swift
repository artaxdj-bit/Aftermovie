import Foundation
import CoreGraphics

/// Immutable source->viewport path. No tracking state and no implicit crop after affine ops.
nonisolated struct CameraPath: Sendable {
    /// Local occurrence clock. A C1 smooth pulse, zero outside its authored window.
    struct ScaleAccent: Codable, Equatable, Sendable {
        let startFrame: Int
        let peakFrame: Int
        let endFrame: Int
        let peakScale: Double
        let anchorX: Double
        let anchorY: Double
        func isValid(frameCount:Int) -> Bool {
            startFrame >= 0 && startFrame < peakFrame && peakFrame < endFrame && endFrame < frameCount &&
                [peakScale,anchorX,anchorY].allSatisfy(\.isFinite) && peakScale > 0 && peakScale <= 8 &&
                (0...1).contains(anchorX) && (0...1).contains(anchorY)
        }
        func weight(at frame: Double) -> Double {
            guard frame > Double(startFrame), frame < Double(endFrame) else { return 0 }
            let u = frame <= Double(peakFrame) ? (frame-Double(startFrame))/Double(peakFrame-startFrame) : (Double(endFrame)-frame)/Double(endFrame-peakFrame)
            return u*u*(3-2*u)
        }
        func scale(at frame: Double) -> Double { 1+(peakScale-1)*weight(at:frame) }
    }
    /// Optional hold followed by a C1 release along the same certified affine locus.
    struct MotionWindow: Codable, Equatable, Sendable {
        let startFrame: Int
        let endFrame: Int
        func isValid(frameCount: Int) -> Bool { startFrame >= 0 && endFrame > startFrame && endFrame < frameCount }
        func progress(frame: Double) -> Double { min(1,max(0,(frame-Double(startFrame))/Double(endFrame-startFrame))) }
    }
    /// Monotone cubic Hermite clock. Slopes specify actual entry/exit velocity
    /// relative to average travel. Nil retains legacy zero-velocity smoothstep.
    struct VelocityTiming: Codable, Equatable, Sendable {
        let entry: Double
        let exit: Double
        var isValid: Bool { entry.isFinite && exit.isFinite && entry >= 0 && exit >= 0 && entry+exit <= 3 }
        func value(_ u: Double) -> Double {
            let t = min(1,max(0,u))
            return (-2*t*t*t+3*t*t) + (t*t*t-2*t*t+t)*entry + (t*t*t-t*t)*exit
        }
    }
    struct Step: Sendable {
        let operationIndex: Int
        let operation: MontageOperation
        let anchor: CGPoint
    }
    let itemID: UUID
    let layerOperationIndex: Int?
    let source: SourceGeometry
    let viewport: CGRect
    let activeFrames: FrameRange
    let sourceRect: CGRect
    var baseline: CGAffineTransform
    let steps: [Step]
    var affineEndpoints: [[Double]]? = nil
    var scaleAccent: ScaleAccent? = nil
    var motionWindow: MotionWindow? = nil
    var velocityTiming: VelocityTiming? = nil
    let validDomain: GeometryPolygon

    /// One constant output-space compensation. No new time-varying motion is introduced.
    func compensated(by scale: Double) -> Self {
        var copy = self
        let m = CGAffineTransform(translationX:-viewport.midX,y:-viewport.midY)
            .concatenating(.init(scaleX:scale,y:scale))
            .concatenating(.init(translationX:viewport.midX,y:viewport.midY))
        copy.baseline = baseline.concatenating(m)
        if let endpoints = affineEndpoints {
            copy.affineEndpoints = endpoints.map { v in
                let n = CGAffineTransform(a:v[0],b:v[1],c:v[2],d:v[3],tx:v[4],ty:v[5]).concatenating(m)
                return [n.a,n.b,n.c,n.d,n.tx,n.ty].map(Double.init)
            }
        }
        return copy
    }

    var interval: ClosedRange<Double> {
        Double(activeFrames.start)/30...Double(activeFrames.end-1)/30
    }
    var signature: String {
        var values = [Double(activeFrames.start),Double(activeFrames.end),Double(sourceRect.minX),Double(sourceRect.minY),Double(sourceRect.width),Double(sourceRect.height)]
        values += [viewport.minX,viewport.minY,viewport.width,viewport.height].map(Double.init)
        values += [Double(source.size.width),Double(source.size.height),source.isOpaque ? 1:0]
        values += [Double(layerOperationIndex ?? -1)]
        let encoded = source.encodedToSource
        values += [encoded.a,encoded.b,encoded.c,encoded.d,encoded.tx,encoded.ty].map(Double.init)
        values += [baseline.a,baseline.b,baseline.c,baseline.d,baseline.tx,baseline.ty].map(Double.init)
        if let affineEndpoints { values += affineEndpoints.flatMap { $0 } }
        if let timing = velocityTiming { values += [-2,timing.entry,timing.exit] }
        if let window = motionWindow { values += [Double(window.startFrame),Double(window.endFrame)] }
        if let a = scaleAccent { values += [Double(a.startFrame),Double(a.peakFrame),Double(a.endFrame),a.peakScale,a.anchorX,a.anchorY] }
        for step in steps {
            values += [Double(step.operationIndex),Double(step.anchor.x),Double(step.anchor.y),0]
            values += step.operation.name.utf8.map(Double.init)
            values += step.operation.values
        }
        return itemID.uuidString+":"+source.mediaID.uuidString+":"+geometrySignature(values)
    }

    func clock(at timestamp: Double) throws -> GeometryClock {
        guard timestamp.isFinite, interval.contains(timestamp) else { throw GeometryEvaluationError.timestampOutsideRange }
        let length = Double(activeFrames.end-activeFrames.start)
        let u = (timestamp*30-Double(activeFrames.start))/length
        return .init(timestamp:timestamp,timelineProgress:u)
    }

    func progress(at clock: GeometryClock) -> Double {
        let n = Double(activeFrames.end-activeFrames.start)
        return min(1,max(0,clock.timelineProgress*n/max(1,n-1)))
    }

    func evaluate(at timestamp: Double) throws -> GeometryFrame { try evaluate(at: clock(at: timestamp)) }
    func evaluate(at clock: GeometryClock) throws -> GeometryFrame {
        guard scaleAccent == nil || (affineEndpoints != nil && scaleAccent!.isValid(frameCount:Int(activeFrames.end-activeFrames.start))) else { throw GeometryEvaluationError.invalidTransform }
        guard motionWindow == nil || (affineEndpoints != nil && motionWindow!.isValid(frameCount:Int(activeFrames.end-activeFrames.start))) else { throw GeometryEvaluationError.invalidTransform }
        guard velocityTiming?.isValid ?? true else { throw GeometryEvaluationError.invalidTransform }
        // Recompute the clock: a caller cannot inject inconsistent stage progress.
        let actual = try self.clock(at: clock.timestamp)
        if let endpoints = affineEndpoints {
            guard endpoints.count == 2, endpoints.allSatisfy({ $0.count == 6 && $0.allSatisfy(\.isFinite) }) else { throw GeometryEvaluationError.invalidTransform }
            let localFrame = actual.timestamp*30-Double(activeFrames.start)
            let u = motionWindow?.progress(frame:localFrame) ?? min(1, max(0, localFrame/Double(max(1,activeFrames.end-activeFrames.start-1))))
            let t = velocityTiming?.value(u) ?? u*u*(3-2*u)
            let v = zip(endpoints[0],endpoints[1]).map { $0+($1-$0)*t }
            var m = CGAffineTransform(a:v[0],b:v[1],c:v[2],d:v[3],tx:v[4],ty:v[5])
            if let accent = scaleAccent {
                let q = accent.scale(at:actual.timestamp*30-Double(activeFrames.start))
                m = m.concatenating(Self.canvasTransform(bounds:viewport,scale:q,center:CGPoint(x:accent.anchorX,y:accent.anchorY)))
            }
            guard m.a*m.d-m.b*m.c > 0 else { throw GeometryEvaluationError.invalidTransform }
            return .init(sourceToOutput:m,clip:viewport,validSourceDomain:validDomain)
        }
        var transform = CGAffineTransform.identity
        for step in steps {
            let p = parameters(step, progress: progress(at: actual))
            let c = step.anchor
            let m = CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(.init(scaleX: p.scale, y: p.scale))
                .concatenating(.init(rotationAngle: p.angle))
                .concatenating(.init(translationX: c.x+p.x, y: c.y+p.y))
            transform = transform.concatenating(m)
        }
        transform = transform.concatenating(baseline)
        let components = [transform.a,transform.b,transform.c,transform.d,transform.tx,transform.ty]
        guard components.allSatisfy(\.isFinite), transform.a*transform.d-transform.b*transform.c > 0 else {
            throw GeometryEvaluationError.invalidTransform
        }
        return .init(sourceToOutput: transform, clip: viewport, validSourceDomain: validDomain)
    }

    func parameters(_ step: Step, progress t: Double) -> (scale: Double, angle: Double, x: Double, y: Double) {
        let op = step.operation, w = Double(sourceRect.width), h = Double(sourceRect.height)
        var s = 1.0, angle = 0.0, x = 0.0, y = 0.0
        switch op.name {
        case "zoom":
            s = op.values[0]+(op.values[1]-op.values[0])*t
        case "pan_left", "pan_right", "pan_up", "pan_down":
            s = 1.15
            let amount = (t-0.5)*op.values[0]
            if op.name == "pan_left" { x = -amount*w }
            if op.name == "pan_right" { x = amount*w }
            if op.name == "pan_up" { y = amount*h }
            if op.name == "pan_down" { y = -amount*h }
        default: break // Planner admits only the above operations into Step.
        }
        return (s,angle,x,y)
    }
}

nonisolated extension CameraPath {
    /// Canvas motion after source framing. No fit, crop or overscan policy is introduced.
    static func canvasTransform(bounds: CGRect, scale: Double = 1, center: CGPoint = .init(x:0.5,y:0.5), x: Double = 0, y: Double = 0, angle:Double = 0) -> CGAffineTransform {
        let anchor = CGPoint(x:bounds.minX+center.x*bounds.width,y:bounds.minY+center.y*bounds.height)
        return CGAffineTransform(translationX:-anchor.x,y:-anchor.y)
            .concatenating(.init(scaleX:scale,y:scale))
            .concatenating(.init(rotationAngle:angle))
            .concatenating(.init(translationX:anchor.x+x*bounds.width,y:anchor.y+y*bounds.height))
    }
}
