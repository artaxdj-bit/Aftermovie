import Foundation

nonisolated struct IntentInterpretationDiagnostic: Codable, Sendable {
    struct Change: Codable, Sendable { let field: String; let value: String }
    var mode = "not invoked"
    var response: [Change]?
}

/// Optional sidecar; old candidate/score/semantic-patch fields are ignored on read.
nonisolated struct MontageRunDiagnostic: Codable, Sendable {
    struct DirectorInput: Codable, Sendable {
        let schemaVersion: Int
        let projectID: UUID
        let revision: String
        let mediaIDs: [String]
        let delivery: String
    }
    var workflow: GenerateWorkflowSnapshot? = nil
    var finishedAt: Date? = nil
    var elapsedSeconds: Double? = nil
    var preparationSeconds: Double? = nil
    var timelinePlan: TimelinePlan? = nil
    var revisionManifest: MontageRevisionManifest? = nil
    var memoryPressureSamples: [DirectorMemoryPressure]? = nil
    var memoryPressure: String? = nil // nil means not measured, never a synthetic normal value.
    var directorInput: DirectorInput? = nil
    var directorRun: DirectorRunTrace? = nil
    var schemaVersion = 1
    let runID: UUID
    let generation: Int
    let startedAt: Date
    let prompt: String
    var targetSeconds: Int
    let controls: MontageControlState
    var interpretation = IntentInterpretationDiagnostic()
    var validation: ValidationResult?
    var revisionID: UUID?
    var status = "preparing"
    var error: String?
    var persistenceWarning: String?
    var render: RenderRunDiagnostic?
}

nonisolated struct RenderRunDiagnostic: Codable, Sendable {
    struct Segment: Codable, Sendable {
        let itemID: UUID
        let sourceID: UUID
        let resolvedPath: String
        let kind: MediaKind
        let frames: FrameRange
        let sourceRange: SourceRange?
        let transition: TransitionDecision
        let framing: String
        let crop: [Double]?
        var directorShotID: String? = nil
    }
    let revisionID: UUID
    let startedAt: Date
    var status: String
    var segments: [Segment] = []
    var elapsedSeconds: Double? = nil
    var renderedSources: [RenderSourceObservation]? = nil
    var musicSourcePath: String?
    var musicSourceStart: Double?
    var musicTimelineStart: Double?
    var musicDuration: Double?
    var musicGain: Double?
    var musicFadeSeconds: Double? = nil
    var look: LookControls?
    var outputPath: String?
    var frameCount: Int64?
    var width: Int?
    var height: Int?
    var fps: Int?
    var error: String?
}
