import Foundation

/// Montage-only observations consumed by CINEMATIC_FLOW; never change source/Event selection.
/// Context belongs to each sample/window; no file-wide VIDEO fallback is permitted.
nonisolated enum CinematicMontageEvidence {
    static let version = 1
    static let revision = "cinematic-data-1-roi2"
    enum State: String, Codable, Sendable { case measured, unknown, failed }
    struct Measurement<T: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
        let state: State
        let value: T?
        let confidence: Double?
        let provenance: String
        static func measured(_ value: T, _ provenance: String, confidence: Double? = nil) -> Self {
            .init(state: .measured, value: value, confidence: confidence, provenance: provenance)
        }
        static func unknown(_ reason: String) -> Self {
            .init(state: .unknown, value: nil, confidence: nil, provenance: reason)
        }
        static func failed(_ reason: String) -> Self {
            .init(state: .failed, value: nil, confidence: nil, provenance: reason)
        }
    }
    struct Context: Codable, Equatable, Sendable {
        let sourceID: UUID
        let sourceDigest: String
        let pts: Double?
        let nativePTS: MontageEvidence.VideoTrimEvidence.Frame?
        let coordinateSpace: String
    }
    struct ROI: Codable, Equatable, Sendable {
        let id: String // sample-local; never a cross-frame identity
        let role: String
        let labels: [String]
        let box: MontageEvidence.Region
    }
    struct Fact: Codable, Equatable, Sendable {
        let domain: String
        let observation: Measurement<String>
    }
    struct Reading: Codable, Equatable, Sendable {
        let regionCount: Int
        let attentionCoverage: Double
        let attentionSpread: Double
        let contrast: Double?
        let complexity: Double // heuristic 0...1, not a calibrated confidence
    }
    struct Sample: Codable, Equatable, Sendable {
        let context: Context
        let sampleIndex: Int
        let facts: [Fact]
        let regions: [ROI]
        let visibility: Measurement<String>
        let attention: Measurement<[MontageEvidence.Region]>
        let reading: Measurement<Reading>
    }
    struct Window: Codable, Equatable, Sendable {
        let eventID: String? // immutable internal ID, nil only for PHOTO
        let eventDescription: String?
        let eventKind: String?
        let observations: [VideoEventAnalysis.Observation]
        let observedPTS: [Double]
        let samples: [Sample]
        let state: State
        let provenance: String
    }
    struct SharpRegion: Codable, Equatable, Sendable {
        let regionID: String
        let box: MontageEvidence.Region
        let meanGradient: Measurement<Double>
        let sampledPixels: Int
    }
    struct PhotoQuality: Codable, Equatable, Sendable {
        let context: Context
        let sourceWidth: Int
        let sourceHeight: Int
        let analysisWidth: Int
        let analysisHeight: Int
        let regions: [SharpRegion]
        let pixelScaleLimit: Double // output pixels/source pixel; 1 = no upsampling
        let sharpnessScaleLimit: Double // heuristic <= pixelScaleLimit
        let scaleRelativeToFit: Double
    }
    struct MotionInterval: Codable, Equatable, Sendable {
        let startPTS: MontageEvidence.VideoTrimEvidence.Frame
        let endPTS: MontageEvidence.VideoTrimEvidence.Frame
        let velocity: CinematicFlowPolicy.VisualMotion
        let residual: Double
        let support: Double
    }
    struct EdgeMotion: Codable, Equatable, Sendable {
        let context: Context
        let sampledPTS: [MontageEvidence.VideoTrimEvidence.Frame]
        let intervals: [MotionInterval]
        let velocity: Measurement<CinematicFlowPolicy.VisualMotion>
        let stability: Measurement<Double>
        let residual: Double?
        let support: Double?
    }
    struct Candidate: Codable, Equatable, Sendable {
        let eventID: String
        let forTrimStart: Double
        let forTrimEnd: Double
        let sourceStart: Double
        let sourceEnd: Double
        let selected: Bool
        let entry: EdgeMotion
        let exit: EdgeMotion
    }
    struct Media: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let revision: String
        let sourceID: UUID
        let sourceDigest: String
        let dependency: String
        let windows: [Window]
        var photoQuality: Measurement<PhotoQuality>
        var candidates: [Candidate] = []
    }
    struct Selected: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let occurrence: Int
        let sourceID: UUID
        let sourceDigest: String
        let eventID: String?
        let window: Window
        let trimStart: Double?
        let trimEnd: Double?
        let trimSamples: [Sample]
        let photoQuality: Measurement<PhotoQuality>
        let candidates: [Candidate]
    }
    struct Boundary: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let dependency: String
        let outgoingSourceID: UUID
        let incomingSourceID: UUID
        let outgoingSourceDigest: String?
        let incomingSourceDigest: String?
        let outgoingPTS: MontageEvidence.VideoTrimEvidence.Frame?
        let incomingPTS: MontageEvidence.VideoTrimEvidence.Frame?
        let coordinateSpace: String
        let compositionAlignment: Measurement<Double>
        let motionReliability: Measurement<Double>
        let horizonTiltConflict: Measurement<Bool>
    }
}
