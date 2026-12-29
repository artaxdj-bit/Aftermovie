import Foundation

/// Library/model analysis is forbidden during Generate. Only the bounded, selected
/// boundary pass can request missing source Vision; captions and full-video analysis stay forbidden.
nonisolated enum MediaAnalysisExecution {
    @TaskLocal static var sourceAnalysisAllowed = true
    @TaskLocal static var boundaryAnalysisAllowed = false
    @TaskLocal static var captionObserved: (@Sendable (Int) -> Void)?
    @TaskLocal static var visionRequestObserved: (@Sendable (String) -> Void)?
    static func requireSourceAnalysis(_ operation: String) throws {
        guard sourceAnalysisAllowed else {
            throw MontageEngineError.analysisNeeded("GENERATE_SOURCE_ANALYSIS_FORBIDDEN: \(operation); run Media Analysis first")
        }
    }
    static func requireBoundaryAnalysis(_ operation: String) throws {
        guard sourceAnalysisAllowed || boundaryAnalysisAllowed else {
            throw MontageEngineError.invalid("BOUNDARY_ANALYSIS_FORBIDDEN: \(operation)")
        }
    }
}
