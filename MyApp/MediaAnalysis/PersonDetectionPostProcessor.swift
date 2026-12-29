import Foundation

nonisolated enum PersonDetectionPostProcessor {
    private static let exactDuplicateIoU = 0.80
    private static let nestedDuplicateIoU = 0.55
    private static let nestedCoverage = 0.85
    private static let partialDuplicateIoU = 0.30
    private static let partialCoverage = 0.92
    private static let partialAreaRatio = 0.30

    static func isDuplicate(
        _ candidate: MediaObjectAnalysis.Detection,
        of prior: MediaObjectAnalysis.Detection
    ) -> Bool {
        let a = candidate.boundingBox
        let b = prior.boundingBox
        let intersection = intersectionArea(a, b)
        let areaA = a.width * a.height
        let areaB = b.width * b.height
        let union = areaA + areaB - intersection
        guard union > 0, min(areaA, areaB) > 0 else { return false }

        let iou = intersection / union
        if iou >= exactDuplicateIoU { return true }

        let smallerCoverage = intersection / min(areaA, areaB)
        if iou >= nestedDuplicateIoU && smallerCoverage >= nestedCoverage {
            return true
        }
        let areaRatio = min(areaA, areaB) / max(areaA, areaB)
        return iou >= partialDuplicateIoU
            && smallerCoverage >= partialCoverage
            && areaRatio >= partialAreaRatio
    }

    static func removePeripheralPortraitFragments(
        from detections: [MediaObjectAnalysis.Detection]
    ) -> [MediaObjectAnalysis.Detection] {
        let people = detections.filter { $0.classLabel == "person" }
        guard let dominant = people.max(by: {
            area($0.boundingBox) < area($1.boundingBox)
        }), area(dominant.boundingBox) >= 0.65 else {
            return detections
        }

        return detections.filter { detection in
            guard detection.classLabel == "person" else {
                return true
            }
            let box = detection.boundingBox
            let dominantBox = dominant.boundingBox
            let isDominant = box.x == dominantBox.x
                && box.y == dominantBox.y
                && box.width == dominantBox.width
                && box.height == dominantBox.height
            if isDominant {
                return true
            }
            let touchesSide = box.x <= 0.005 || box.x + box.width >= 0.995
            return !touchesSide
                || box.width >= 0.20
                || area(box) >= 0.10
                || detection.confidence >= dominant.confidence
        }
    }

    private static func area(_ box: MediaObjectAnalysis.BoundingBox) -> Double {
        box.width * box.height
    }

    private static func intersectionArea(
        _ a: MediaObjectAnalysis.BoundingBox,
        _ b: MediaObjectAnalysis.BoundingBox
    ) -> Double {
        let width = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let height = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        return width * height
    }
}
