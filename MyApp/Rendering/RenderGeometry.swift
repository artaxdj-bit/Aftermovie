import CoreImage
import CoreGraphics

nonisolated enum RenderGeometry {
    /// Current aspect-fit plans use same-source Smart Fill. The explicit matte
    /// remains available for lossless replay of previously persisted plans.
    static func montageBackground(_ source: CIImage, viewport: CGRect, style: String?) -> CIImage {
        guard style == "cinematicMatte" else {
            let plate = sameSourceBackground(source,viewport:viewport)
            return style == "sameSourceBlurDimmed" ? plate.applyingFilter("CIColorControls",parameters:[kCIInputBrightnessKey:-0.06]) : plate
        }
        let small = source.applyingFilter("CILanczosScaleTransform",parameters:[kCIInputScaleKey:0.025,kCIInputAspectRatioKey:1])
        let average = small.applyingFilter("CIAreaAverage",parameters:[kCIInputExtentKey:CIVector(cgRect:small.extent)])
            .clampedToExtent().cropped(to:viewport)
            .applyingFilter("CIColorControls",parameters:[kCIInputSaturationKey:0.25])
            .applyingFilter("CIColorMatrix",parameters:[
                "inputRVector":CIVector(x:0.045,y:0,z:0,w:0),
                "inputGVector":CIVector(x:0,y:0.045,z:0,w:0),
                "inputBVector":CIVector(x:0,y:0,z:0.045,w:0),
                "inputBiasVector":CIVector(x:0.004,y:0.006,z:0.009,w:0)])
        let shade = CIFilter(name:"CISmoothLinearGradient",parameters:[
            "inputPoint0":CIVector(x:viewport.midX,y:viewport.minY),
            "inputPoint1":CIVector(x:viewport.midX,y:viewport.maxY),
            "inputColor0":CIColor(red:0.01,green:0.014,blue:0.02,alpha:0.7),
            "inputColor1":CIColor(red:0.01,green:0.014,blue:0.02,alpha:0)])!.outputImage!
        return shade.composited(over:average).cropped(to:viewport)
    }

    static func sameSourceBackground(_ source:CIImage, viewport:CGRect) -> CIImage {
        let radius = min(viewport.width,viewport.height)*0.025
        let raster = source.extent
        let scale = max((viewport.width+8*radius)/raster.width,(viewport.height+8*radius)/raster.height)
        let transform = CGAffineTransform(translationX:-raster.midX,y:-raster.midY)
            .concatenating(.init(scaleX:scale,y:scale))
            .concatenating(.init(translationX:viewport.midX,y:viewport.midY))
        return blurredPlate(source,transform:transform,viewport:viewport,radius:radius)
    }

    private static func blurredPlate(_ source:CIImage, transform:CGAffineTransform, viewport:CGRect, radius:Double) -> CIImage {
        let sampleScale = 0.25
        // Explicit reconstruction filter prevents aliasing while reducing the plate.
        return source.applyingFilter("CILanczosScaleTransform",parameters:[
                kCIInputScaleKey:transform.a*sampleScale,kCIInputAspectRatioKey:1])
            .transformed(by:.init(translationX:transform.tx*sampleScale,y:transform.ty*sampleScale))
            .applyingFilter("CIGaussianBlur",parameters:[kCIInputRadiusKey:radius*sampleScale])
            .applyingFilter("CIColorMatrix",parameters:["inputAVector":CIVector(x:0,y:0,z:0,w:0),
                "inputBiasVector":CIVector(x:0,y:0,z:0,w:1)])
            .transformed(by:.init(scaleX:1/sampleScale,y:1/sampleScale))
            .cropped(to:viewport)
    }

}
