import Foundation

nonisolated struct MediaPeopleAnalysis: Codable, Sendable {
    struct BoundingBox: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Point: Codable, Sendable {
        let x: Double
        let y: Double
        let confidence: Double?
    }

    struct Person: Codable, Sendable {
        let boundingBox: BoundingBox
        let confidence: Double
    }

    struct Face: Codable, Sendable {
        let boundingBox: BoundingBox
        let confidence: Double
    }

    struct Joint: Codable, Sendable {
        let name: String
        let point: Point
    }

    struct Pose: Codable, Sendable {
        let personIndex: Int?
        let joints: [Joint]
    }

    struct Sample: Codable, Sendable {
        let sampleIndex: Int
        let timeOffset: TimeInterval?
        let people: [Person]
        let faces: [Face]
        let poses: [Pose]
    }

    let samples: [Sample]
    /// Pose association/visibility uses all joints during analysis. Only the joints
    /// used by PHOTO facts and caption policy belong in saved evidence.
    var persisted: Self {
        let names: Set<String> = [
            "root", "neck_1_joint", "left_shoulder_1_joint", "right_shoulder_1_joint",
            "left_hand_joint", "right_hand_joint", "right_upLeg_joint",
        ]
        return .init(
            samples: samples.map { sample in
                .init(
                    sampleIndex: sample.sampleIndex, timeOffset: sample.timeOffset, people: sample.people,
                    faces: sample.faces,
                    poses: sample.poses.map {
                        .init(personIndex: $0.personIndex, joints: $0.joints.filter { names.contains($0.name) })
                    })
            })
    }

}
