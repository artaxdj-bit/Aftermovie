import Foundation

nonisolated struct MediaSemanticAnalysis: Sendable {
    struct Sample: Sendable {
        let sampleIndex: Int
        let margins: [String: Float]
        let actualTime: TimeInterval?
        let shotScale: ShotScale
        let viewpoint: Viewpoint
        let actionEvent: ActionEvent
        let sceneContext: SceneContext
        let candidateRole: CandidateRole
    }

    enum ShotScale: String, Sendable {
        case wide
        case medium
        case close
        case detail
    }

    enum Viewpoint: String, Sendable {
        case eyeLevel
        case highAngle
        case lowAngle
        case topDown
        case aerial
    }

    enum ActionEvent: String, Sendable {
        case none
        case posing
        case walking
        case running
        case ridingDriving
        case eatingDrinking
        case photographing
        case observing
        case talkingInteracting
        case performingDancing
        case swimmingWaterActivity
        case sportActivity
        case otherActivity

    }

    enum SceneContext: String, Sendable {
        case urbanStreet
        case architectureLandmark
        case natureLandscape
        case waterCoast
        case interior
        case foodDining
        case transportTransit
        case marketShopping
    }

    enum CandidateRole: String, Sendable {
        case establishing, hero, portrait, action, reaction, detail, atmosphere, context
    }


    let samples: [Sample]

}
