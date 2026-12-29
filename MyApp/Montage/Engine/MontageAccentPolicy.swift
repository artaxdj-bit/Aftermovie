import CoreGraphics
import Foundation

/// Camera path of a shot (Renderer CameraPath) and its single technique decision.
nonisolated enum MontageAccentPolicy {
    static func path(camera:MontagePlan.Camera,composition:MontagePlan.Composition,sourceID:UUID,
                     frames:Int,scale:CameraPath.ScaleAccent? = nil,kind:MediaKind = .image) -> CameraPath {
        let size = CGSize(width:composition.sourceWidth!,height:composition.sourceHeight!)
        let source = SourceGeometry(mediaID:sourceID,kind:kind,size:size)
        return .init(itemID:sourceID,layerOperationIndex:nil,source:source,viewport:CGRect(x:0,y:0,width:1280,height:720),
            activeFrames:.init(start:0,end:Int64(frames)),sourceRect:CGRect(origin:.zero,size:size),baseline:.identity,
            steps:[],affineEndpoints:camera.affineEndpoints,scaleAccent:scale,motionWindow:camera.motionWindow,velocityTiming:camera.velocityTiming,validDomain:source.validDomain)
    }
    static func regions(_ composition:MontagePlan.Composition) -> [CGRect] {
        let w = Double(composition.sourceWidth!),h = Double(composition.sourceHeight!)
        // Contain protects the entire source, including subjects between VIDEO observations.
        if composition.mode == "contain" { return [CGRect(x:0,y:0,width:w,height:h)] }
        return composition.protectedRegions.map { CGRect(x:$0.x*w,y:$0.y*h,width:$0.width*w,height:$0.height*h) }
    }
    /// Technique of every shot: uninterrupted observation, no accent pulse.
    static let technique = MontagePlan.Technique(name:"continuousObservation",intensity:0,rationale:"CINEMATIC_FLOW: uninterrupted source observation, no accent")
}
