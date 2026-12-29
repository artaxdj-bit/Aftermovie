import CryptoKit
import Foundation
import Darwin

nonisolated struct DirectorMessage: Codable, Sendable, Equatable {
    let role: String
    let content: String
    var dictionary: [String: any Sendable] { ["role": role, "content": content] }
}
nonisolated struct DirectorModelCall: Sendable {
    let phase: String
    let messages: [DirectorMessage]
    let maxOutputTokens: Int
    var resetSession: Bool = false
}
nonisolated struct DirectorModelOutput: Sendable {
    let text: String
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var seconds: Double = 0
    var activeBytes: Int = 0
    var peakBytes: Int = 0
    var performance: DirectorCallPerformance? = nil
}
/// Wall-clock MLX boundaries; prefill includes materializing the first sample.
nonisolated struct DirectorCallPerformance: Codable, Sendable {
    var reusedKVTokens: Int? = nil
    var prefilledTokens: Int? = nil
    var cachePreparationTokens: Int? = nil
    var iteratorInputTokens: Int? = nil
    var runtimeInputPreparationSeconds: Double = 0
    var mlxPrefillSeconds: Double? = nil
    var decodeSeconds: Double? = nil
    var decodeTokensPerSecond: Double? = nil
    var memoryPressure: DirectorMemoryPressure? = nil
    var partialResponse: String? = nil
    var sampledTokens: Int = 0
    var memoryGuardSeconds: Double? = nil
    var streamDrainSeconds: Double? = nil
    var finishReason: String = "incomplete"
}
/// Boundary samples only; no timer, subprocess or inference-stream synchronization.
nonisolated struct DirectorMemoryPressure: Codable, Sendable {
    let measuredAt: Date
    let state: String
    let level: Int?
    let error: String?
    static func sample() -> Self {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 {
            return .init(measuredAt: Date(), state: "measured", level: Int(value), error: nil)
        }
        return .init(measuredAt: Date(), state: "measurement_error", level: nil, error: String(cString: strerror(errno)))
    }
}

nonisolated struct DirectorRunTrace: Codable, Sendable {
    struct Event: Codable, Sendable {
        let kind: String
        let phase: String
        var elapsedSeconds: Double? = nil
        var input: String? = nil
        var output: String? = nil
        var issues: [GenerationIssue]? = nil
    }
    var events: [Event]? = nil
    struct InputSize: Codable, Sendable {
        let bytes: Int
        /// Raw data count from the model tokenizer, without chat special tokens.
        /// Not additive across BPE boundaries; full chat input is measured separately.
        let tokens: Int
    }
    struct Call: Codable, Sendable {
        let phase: String
        let inputTokens: Int
        var outputTokens: Int
        var seconds: Double
        var activeBytes: Int
        var peakBytes: Int
        var inputSHA256: String? = nil
        var outputSHA256: String? = nil
        var engineTokenCountSeconds: Double? = nil
        var messages: [DirectorMessage]? = nil
        var response: String? = nil
        var telemetryState: String? = nil
        var performance: DirectorCallPerformance? = nil
        var failureReason: String? = nil
        var inputSections: [String: InputSize]? = nil
    }
    var modelLoadSeconds: Double? = nil
    var modelReused: Bool? = nil
    var inputTokenizations: Int? = nil
    var inputTokenCacheHits: Int? = nil
    var tokenCountRequests: Int? = nil
    var tokenCountingSeconds: Double? = nil
    var wireFormat: String? = nil
    var contextMode: String? = nil
    var indexBlocks: [InputSize]? = nil
    var selectedIDs: [String]? = nil
    var mode = "creativeDirection"
    var calls: [Call] = []
    var reviewedIDs: [String] = []
}
/// Keeps partial telemetry without changing the error observed by orchestration.
nonisolated struct DirectorInferenceFailure: Error {
    let cause: Error
    let partial: DirectorModelOutput
}

nonisolated struct DirectorRunResult: Sendable {
    let timeline: TimelinePlan
    let trace: DirectorRunTrace
}

