import Foundation

nonisolated struct MediaCard: Identifiable, Codable, Sendable {
    let id: UUID
    let kind: MediaKind
    let fileName: String
    let latitude: Double?
    let longitude: Double?
    let normalizedPlace: String?
    let width: Int
    let height: Int
    let duration: TimeInterval?
    let peopleAnalysis: MediaPeopleAnalysis?
    let compositionAnalysis: MediaCompositionAnalysis?
    let objectAnalysis: MediaObjectAnalysis?
    let subjectAnalysis: MediaSubjectAnalysis?
    var sceneUnderstanding: MediaSceneUnderstanding?

    var captionAnalysis: MediaCaptionAnalysis? = nil

    var inspector: MediaInspectorAnalysis? = nil


}
