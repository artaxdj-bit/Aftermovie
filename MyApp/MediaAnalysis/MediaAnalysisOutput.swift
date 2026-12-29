import Foundation

nonisolated struct MediaAnalysisOutput: Sendable {
    let card: MediaCard
    let videoTemporalAnalysis: VideoTemporalAnalysis?
    let segmentEditingFeatures: SegmentEditingFeatures?
    let sourceContentDigest: String
}
