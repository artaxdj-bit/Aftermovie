import Foundation
import CoreGraphics

/// Ephemeral mathematical contracts. No decoder, CI graph, model or persistence ownership.
nonisolated struct SourceGeometry: Sendable {
    let mediaID: UUID
    let kind: MediaKind
    /// Authoritative display-oriented pixels, origin zero. Orientation is already applied.
    let size: CGSize
    let validDomain: GeometryPolygon
    let isOpaque: Bool
    /// Display calibration included in the stable coverage signature.
    let encodedToSource: CGAffineTransform

    init(mediaID: UUID, kind: MediaKind, size: CGSize,
         validDomain: GeometryPolygon? = nil, isOpaque: Bool = true,
         encodedToSource: CGAffineTransform = .identity) {
        self.mediaID = mediaID; self.kind = kind; self.size = size
        self.validDomain = validDomain ?? .rectangle(CGRect(origin: .zero, size: size))
        self.isOpaque = isOpaque
        self.encodedToSource = encodedToSource
    }

}

/// Counterclockwise convex vertices in oriented source pixels. No alpha-mask approximation.
nonisolated struct GeometryPolygon: Sendable {
    let vertices: [CGPoint]
    static func rectangle(_ r: CGRect) -> Self { .init(vertices: r.geometryCorners) }
    var isValid: Bool {
        guard vertices.count >= 3, vertices.allSatisfy(\.geometryFinite) else { return false }
        var positive = false
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i+1)%vertices.count]
            if a == b { return false }
            for p in vertices {
                let cross = (b.x-a.x)*(p.y-a.y)-(b.y-a.y)*(p.x-a.x)
                if !cross.isFinite || cross < -1e-9 { return false }
                if cross > 1e-9 { positive = true }
            }
        }
        return positive
    }
    func contains(_ p: CGPoint, margin: Double = 0, tolerance: Double = 1e-9) -> Bool {
        guard p.geometryFinite, margin.isFinite, margin >= 0 else { return false }
        for i in vertices.indices {
            let a = vertices[i], b = vertices[(i+1)%vertices.count]
            let dx = Double(b.x-a.x), dy = Double(b.y-a.y)
            let cross = dx*Double(p.y-a.y)-dy*Double(p.x-a.x)
            if !cross.isFinite || cross < (margin-tolerance)*hypot(dx,dy) { return false }
        }
        return !vertices.isEmpty
    }
    func clipped(to r: CGRect) -> Self {
        var points = vertices
        let edges: [(CGPoint, CGPoint)] = r.geometryCorners.indices.map {
            (r.geometryCorners[$0], r.geometryCorners[($0+1)%4])
        }
        for (a,b) in edges {
            let input = points; points = []
            guard !input.isEmpty else { break }
            func distance(_ p: CGPoint) -> CGFloat { (b.x-a.x)*(p.y-a.y)-(b.y-a.y)*(p.x-a.x) }
            for i in input.indices {
                let p = input[i], q = input[(i+1)%input.count], dp = distance(p), dq = distance(q)
                if dp >= 0 { points.append(p) }
                if (dp < 0) != (dq < 0) {
                    let t = dp/(dp-dq)
                    points.append(CGPoint(x: p.x+t*(q.x-p.x), y: p.y+t*(q.y-p.y)))
                }
            }
        }
        var unique: [CGPoint] = []
        for p in points where unique.last != p { unique.append(p) }
        if unique.count > 1, unique.first == unique.last { unique.removeLast() }
        return .init(vertices: unique)
    }
}

nonisolated enum GeometryPlacement: String, Sendable { case fit, fill }
nonisolated enum BackgroundDecision: Equatable, Sendable {
    case none, black, sameSourceBlur
}
nonisolated struct GeometryConstraint: Sendable {
    enum Value: Sendable {
        case placement(GeometryPlacement)
        case center(CGPoint)          // normalized SOURCE anchor
        case crop(CGRect)             // normalized SOURCE, explicit clip boundary
        case scale(Double)            // exact baseline multiplier
        case angle(Double)            // exact baseline roll, degrees CCW
        case protectedRegion(CGRect)  // normalized SOURCE, full containment
        case fullCoverage(Bool)
        case background(BackgroundDecision)
    }
    enum Strength: Sendable { case authored, technical, evidenceSoft }
    let value: Value
    var strength: Strength = .authored
    var precedence: Int = 2
    var provenance: String = "explicit geometry input"
}

nonisolated struct GeometryObservation: Sendable {
    enum Kind: String, Sendable { case face, subject, attention, object }
    let kind: Kind
    let box: CGRect                 // normalized oriented source
    var confidence: Double? = nil
    var sampleIndex: Int = 0
    var sourceTime: Double? = nil
    var provenance: String = "caller"
}

nonisolated struct GeometryInput: Sendable {
    let itemID: UUID
    var operationIndex: Int? = nil
    let source: SourceGeometry
    let viewport: CGRect
    let activeFrames: FrameRange
    var constraints: [GeometryConstraint] = []
    var evidence: [GeometryObservation] = []
    /// Caller must resolve scope/negations from author text. This core never parses prose.
    var authoredCompositionResolved: Bool = false
    /// Mathematical source-space guard. Zero means geometry edges, not sampler certification.
    var filterSupport: Double = 0
    /// Production composition policy; strict is retained for independent mathematical contracts.
    var smartFill: Bool = true
}

nonisolated struct GeometryDiagnostic: Equatable, Sendable {
    enum Code: String, Sendable {
        case invalidInput, invalidOperation, conflictingConstraints, unsupportedOperation
        case insufficientEvidence, unresolvedAuthoredComposition
        case coverageFailure, coverageUncertified, protectionFailure, sampledProtectionOnly
        case automaticFit, measurementRequired, transitionBoundaryRequired
    }
    let code: Code
    let itemID: UUID
    let layerOperationIndex: Int?
    let operationIndex: Int?
    let interval: ClosedRange<Double>?
    let detail: String
    var provenance: [String] = []
}

nonisolated struct GeometryClock: Sendable {
    let timestamp: Double            // absolute timeline seconds, 30 Hz timebase
    let timelineProgress: Double     // same clock as evaluatedFrame, before op normalization
}
nonisolated struct GeometryFrame: Sendable {
    let sourceToOutput: CGAffineTransform
    let clip: CGRect
    let validSourceDomain: GeometryPolygon
}
nonisolated struct CoverageCertificate: Sendable {
    enum Status: String, Sendable { case certified, rejected, uncertain, notRequired }
    let status: Status
    let interval: ClosedRange<Double>
    let checkedIntervals: Int
    let witnessTime: Double?
    let filterSupport: Double
    let viewport: CGRect
    let domainSignature: String
    let pathSignature: String
    let detail: String
}
nonisolated struct GeometryPlan: Sendable {
    let itemID: UUID
    let background: BackgroundDecision
    let diagnostics: [GeometryDiagnostic]
    /// One affine block is currently executable by this autonomous core.
    let cameraPath: CameraPath
    let coverage: CoverageCertificate
}
nonisolated enum GeometryPlanningResult: Sendable {
    case planned(GeometryPlan)
    case infeasible([GeometryDiagnostic])
    var plan: GeometryPlan? { if case .planned(let p) = self { return p }; return nil }
    var diagnostics: [GeometryDiagnostic] {
        switch self { case .planned(let p): p.diagnostics; case .infeasible(let d): d }
    }
}
nonisolated enum GeometryEvaluationError: Error { case timestampOutsideRange, invalidTransform }

extension CGRect {
    nonisolated var geometryFinitePositive: Bool {
        [origin.x,origin.y,size.width,size.height,maxX,maxY].allSatisfy(\.isFinite) && size.width > 0 && size.height > 0
    }
    nonisolated var geometryCorners: [CGPoint] {
        [.init(x:minX,y:minY), .init(x:maxX,y:minY), .init(x:maxX,y:maxY), .init(x:minX,y:maxY)]
    }
    nonisolated var geometryUnitBox: Bool {
        geometryFinitePositive && minX >= 0 && minY >= 0 && maxX <= 1 && maxY <= 1
    }
}
extension CGPoint {
    nonisolated var geometryFinite: Bool { x.isFinite && y.isFinite }
}

/// Stable non-cryptographic fingerprint for ephemeral proof identity; never Swift Hasher.
nonisolated func geometrySignature(_ values: [Double]) -> String {
    var h: UInt64 = 14695981039346656037
    for value in values {
        var bits = value.bitPattern
        for _ in 0..<8 { h = (h ^ (bits & 255)) &* 1099511628211; bits >>= 8 }
    }
    return String(h, radix: 16)
}
