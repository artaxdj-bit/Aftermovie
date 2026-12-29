import Foundation
import Vision

nonisolated struct PeopleAnalyzer: Sendable {
    private let maximumDimension = 512
    private let faceMaximumDimension = 1024

    func analyze(
        samples preparedSamples: [PreparedMediaSample]
    ) async -> MediaPeopleAnalysis? {
        var samples: [MediaPeopleAnalysis.Sample] = []
        for prepared in preparedSamples {
            if Task.isCancelled { break }
            guard let image = prepared.image(maximumDimension: maximumDimension),
                  let faceImage = prepared.image(maximumDimension: faceMaximumDimension),
                  let sample = sample(
                from: image,
                faceImage: faceImage,
                timeOffset: prepared.timeOffset,
                sampleIndex: prepared.sampleIndex
                ) else { continue }
            samples.append(sample)
        }
        return samples.isEmpty ? nil : MediaPeopleAnalysis(samples: samples)
    }

    private func sample(
        from image: CGImage,
        faceImage: CGImage,
        timeOffset: TimeInterval?,
        sampleIndex: Int
    ) -> MediaPeopleAnalysis.Sample? {
        let peopleRequest = VNDetectHumanRectanglesRequest()
        peopleRequest.revision = VNDetectHumanRectanglesRequestRevision2
        peopleRequest.upperBodyOnly = true

        let faceRectanglesRequest = VNDetectFaceRectanglesRequest()
        let poseRequest = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        let faceHandler = VNImageRequestHandler(cgImage: faceImage)
        let performedPeopleAndPose =
            (try? handler.perform([
                peopleRequest,
                poseRequest,
            ])) != nil

        let performedFaceRectangles = (try? faceHandler.perform([faceRectanglesRequest])) != nil
        guard performedPeopleAndPose, performedFaceRectangles else {
            return nil
        }

        let detectedFaces = faceRectanglesRequest.results ?? []
        let people = peopleRequest.results?.map(person(from:)) ?? []
        let poses = associate(
            poseRequest.results?.compactMap(pose(from:)) ?? [],
            with: people
        )
        return MediaPeopleAnalysis.Sample(
            sampleIndex: sampleIndex,
            timeOffset: timeOffset,
            people: people,
            faces: detectedFaces.map {
                .init(boundingBox: boundingBox(from: $0.boundingBox), confidence: Double($0.confidence))
            },
            poses: poses
        )
    }

    private func person(from observation: VNHumanObservation) -> MediaPeopleAnalysis.Person {
        MediaPeopleAnalysis.Person(
            boundingBox: boundingBox(from: observation.boundingBox),
            confidence: Double(observation.confidence)
        )
    }

    private func pose(
        from observation: VNHumanBodyPoseObservation
    ) -> MediaPeopleAnalysis.Pose? {
        guard let recognizedPoints = try? observation.recognizedPoints(.all) else {
            return nil
        }
        let joints: [MediaPeopleAnalysis.Joint] = recognizedPoints.compactMap {
            (name, point) -> MediaPeopleAnalysis.Joint? in
            guard point.confidence > 0 else { return nil }
            return MediaPeopleAnalysis.Joint(
                name: name.rawValue.rawValue,
                point: MediaPeopleAnalysis.Point(
                    x: Double(point.location.x),
                    y: Double(point.location.y),
                    confidence: Double(point.confidence)
                )
            )
        }
        .sorted { $0.name < $1.name }
        return joints.isEmpty ? nil : MediaPeopleAnalysis.Pose(personIndex: nil, joints: joints)
    }

    private func associate(
        _ poses: [MediaPeopleAnalysis.Pose],
        with people: [MediaPeopleAnalysis.Person]
    ) -> [MediaPeopleAnalysis.Pose] {
        var used = Set<Int>()
        return poses.map { pose in
            let joints = pose.joints.filter { ($0.point.confidence ?? 0) >= 0.25 }
            let match = people.indices.filter { !used.contains($0) }.map { index in
                let box = people[index].boundingBox
                let inside = joints.filter {
                    $0.point.x >= box.x && $0.point.x <= box.x + box.width
                        && $0.point.y >= box.y && $0.point.y <= box.y + box.height
                }.count
                return (index, joints.isEmpty ? 0 : Double(inside) / Double(joints.count))
            }.max { $0.1 < $1.1 }
            let personIndex = match.flatMap { $0.1 >= 0.35 ? $0.0 : nil }
            if let personIndex { used.insert(personIndex) }
            return MediaPeopleAnalysis.Pose(personIndex: personIndex, joints: pose.joints)
        }
    }

    private func boundingBox(from rect: CGRect) -> MediaPeopleAnalysis.BoundingBox {
        MediaPeopleAnalysis.BoundingBox(
            x: rect.origin.x,
            y: rect.origin.y,
            width: rect.width,
            height: rect.height
        )
    }
}
