import CoreImage
import Foundation

/// The dissolve between two finished frames; source fit/fill belongs to RenderGeometry.
nonisolated enum RenderTransitions {
    static func montage(_ shot: MontagePlan.Shot, frame: Int64, outgoing: CVPixelBuffer, incoming: CVPixelBuffer,
                        context: CIContext, pool: CVPixelBufferPool?) throws -> CVPixelBuffer {
        guard let progress = MontageTransitionExecution.progress(shot, frame: frame) else { return incoming }
        if progress <= 0 { return outgoing }; if progress >= 1 { return incoming }
        let first = CIImage(cvPixelBuffer: outgoing), second = CIImage(cvPixelBuffer: incoming)
        let result = first.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: second, kCIInputTimeKey: progress]).cropped(to: second.extent)
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess, let output else { throw RenderError.cannotCreateFrame }
        context.render(result, to: output, bounds: result.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return output
    }
}
