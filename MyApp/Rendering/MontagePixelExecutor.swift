import CoreImage
import CoreGraphics
import Foundation

/// Executes the engine's affine path and bounded linear-sRGB grade, without a preset lookup.
nonisolated enum MontagePixelExecutor {
    /// ImageIO's oriented thumbnail is capped at 4096 pixels. Its raster coordinates
    /// must be calibrated back to the Engine's oriented native-pixel domain BEFORE
    /// the single authored camera transform; this is decode normalization, not a zoom.
    static func canonicalSource(_ source:CIImage,shot:MontagePlan.Shot) throws -> CIImage {
        guard let w = shot.composition.sourceWidth,let h = shot.composition.sourceHeight,
              source.extent.origin == .zero,source.extent.width > 0,source.extent.height > 0,
              // A reduced raster rounds either side to a whole pixel.
              abs(source.extent.height-source.extent.width*Double(h)/Double(w)) <= 1.1*max(1,Double(h)/Double(w)) else {
            throw RenderError.operationUnavailable("MontagePlan oriented source raster/aspect mismatch: \(shot.canonicalID)")
        }
        return source.transformed(by:.init(scaleX:Double(w)/source.extent.width,y:Double(h)/source.extent.height))
    }
    static func image(_ decoded: CIImage, shot: MontagePlan.Shot, frame: Int64) throws -> CIImage {
        // Export preflight validates this immutable shot once before the frame loop.
        let source = try canonicalSource(decoded,shot:shot)
        let bounds = CGRect(x:0,y:0,width:1280,height:720)
        let path = MontageShotExecution.cameraPath(shot)
        let matrix = try path.evaluate(at:Double(frame-Int64(shot.startFrame))/30).sourceToOutput
        let accent = shot.technique.accent
        let weight = accent?.weight(at:Double(frame-Int64(shot.startFrame))) ?? 0
        let color = shot.color
        func grade(_ image:CIImage) throws -> CIImage {
            try Self.grade(image,color:color,exposureEV:(accent?.exposureEV ?? 0)*weight,saturation:1+((accent?.saturation ?? 1)-1)*weight,
                           colour:shot.reveal?.colour(at:Int(frame)-shot.startFrame) ?? 1)
        }
        let graded = try grade(source)
        // The existing Smart Fill plate is built from the original source, then
        // receives the same grade. Grade the delivered low-frequency background
        // explicitly; evaluating a nonlinear source kernel at blur sampling points
        // aliases differently for native and thumbnail rasters.
        let composed: CIImage
        if shot.composition.background == "none" {
            composed = graded.clampedToExtent().transformed(by:matrix).cropped(to:bounds)
        } else {
            let background = try grade(RenderGeometry.montageBackground(source,viewport:bounds,style:shot.composition.background))
            composed = graded.transformed(by:matrix).composited(over:background).cropped(to:bounds)
        }
        if let snap = shot.snap,Int(frame)-shot.startFrame >= snap.flashFrame {
            let plate = try Self.grade(RenderGeometry.montageBackground(source,viewport:bounds,style:"sameSourceBlur"),color:color,exposureEV:-0.6)
            return faded(snapped(composed,picture:source.extent.applying(matrix).intersection(bounds),snap:snap,at:Int(frame)-shot.startFrame,over:plate),shot:shot,frame:frame)
        }
        return faded(composed,shot:shot,frame:frame)
    }
    /// `Shot.snap`: the picture drawn in a little, in a thin white frame with a soft shadow over its own darker plate, under one soft flash.
    private static func snapped(_ composed:CIImage,picture:CGRect,snap:MontagePlan.Shot.Snap,at frame:Int,over plate:CIImage) -> CIImage {
        let bounds = CGRect(x:0,y:0,width:1280,height:720), scale = 1-(1-snap.scale)*snap.settled(at:frame)
        let placed = CGAffineTransform(translationX:-bounds.midX,y:-bounds.midY).concatenating(.init(scaleX:scale,y:scale))
            .concatenating(.init(translationX:bounds.midX,y:bounds.midY))
        let cell = picture.applying(placed), paper = cell.insetBy(dx:-snap.border,dy:-snap.border)
        let shadow = CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0.45)).cropped(to:paper.offsetBy(dx:0,dy:-6)).applyingGaussianBlur(sigma:12)
        let sheet = composed.clampedToExtent().transformed(by:placed).cropped(to:cell)
            .composited(over:CIImage(color:CIColor(red:0.97,green:0.965,blue:0.95)).cropped(to:paper))
            .composited(over:shadow.composited(over:plate)).cropped(to:bounds)
        let flash = snap.flash(at:frame)
        guard flash > 0 else { return sheet }
        // The light of a flash: the picture itself brightens, with a breath of white over the shadows.
        return sheet.applyingFilter("CIColorMatrix",parameters:["inputRVector":CIVector(x:1+flash,y:0,z:0,w:0),"inputGVector":CIVector(x:0,y:1+flash,z:0,w:0),
            "inputBVector":CIVector(x:0,y:0,z:1+0.95*flash,w:0),"inputBiasVector":CIVector(x:0.03*flash,y:0.03*flash,z:0.028*flash,w:0)]).applyingFilter("CIColorClamp")
    }
    /// `Shot.panels`: `images` are its PHOTO in the same order (decoded, oriented). A panel that joins fades in and rises
    /// into place over `enterFrames`.
    static func panels(_ images: [CIImage], shot: MontagePlan.Shot, frame: Int64) throws -> CIImage {
        guard let panels = shot.panels,panels.count == images.count,let first = panels.first else { throw RenderError.unsupportedPlan }
        let bounds = CGRect(x:0,y:0,width:1280,height:720)
        func canonical(_ image:CIImage,_ panel:MontagePlan.Panel) -> CIImage {
            image.transformed(by:.init(scaleX:Double(panel.sourceWidth)/image.extent.width,y:Double(panel.sourceHeight)/image.extent.height))
        }
        // Prints lie on a darker plate, so that the paper stands out.
        var composed = try grade(RenderGeometry.montageBackground(canonical(images[0],first),viewport:bounds,style:"sameSourceBlur"),color:first.color,
                                 exposureEV:first.angle == nil ? 0 : -0.7)
        func eased(_ t: Double) -> Double { let u = min(1,max(0,t)); return u*u*(3-2*u) }
        for (image,panel) in zip(images,panels) {
            guard let cell = panel.rect,panel.affineEndpoints.count == 2 else { throw RenderError.unsupportedPlan }
            let clock = Double(Int(frame)-panel.startFrame)
            let t = eased(clock/Double(max(1,panel.endFrame-panel.startFrame-1)))
            let v = zip(panel.affineEndpoints[0],panel.affineEndpoints[1]).map { $0+($1-$0)*t }
            var picture = try grade(canonical(image,panel),color:panel.color).clampedToExtent()
                .transformed(by:.init(a:v[0],b:v[1],c:v[2],d:v[3],tx:v[4],ty:v[5])).cropped(to:cell)
            if let angle = panel.angle {
                composed = printed(picture,cell:cell,panel:panel,angle:angle,entered:min(1,(clock+1)/Double(panel.enterFrames+1)),over:composed).cropped(to:bounds)
                continue
            }
            if panel.border > 0 {
                picture = picture.composited(over:CIImage(color:CIColor(red:0.96,green:0.96,blue:0.95)).cropped(to:cell.insetBy(dx:-panel.border,dy:-panel.border)))
            }
            if Int(frame)-panel.startFrame < panel.enterFrames {
                let weight = eased((clock+1)/Double(panel.enterFrames+1))
                picture = picture.transformed(by:.init(translationX:0,y:-24*(1-weight)))
                    .applyingFilter("CIColorMatrix",parameters:["inputRVector":CIVector(x:weight,y:0,z:0,w:0),"inputGVector":CIVector(x:0,y:weight,z:0,w:0),
                        "inputBVector":CIVector(x:0,y:0,z:weight,w:0),"inputAVector":CIVector(x:0,y:0,z:0,w:weight)])
            }
            composed = picture.composited(over:composed).cropped(to:bounds)
        }
        return faded(composed,shot:shot,frame:frame)
    }
    /// A paper print: the picture on white paper with a wide lower edge and a soft shadow, tilted about its centre. It lands
    /// from slightly above: larger, more tilted and transparent at `entered` 0.
    private static func printed(_ picture:CIImage,cell:CGRect,panel:MontagePlan.Panel,angle:Double,entered:Double,over base:CIImage) -> CIImage {
        let foot = panel.foot ?? 0
        let paper = CGRect(x:cell.minX-panel.border,y:cell.minY-panel.border-foot,width:cell.width+2*panel.border,height:cell.height+2*panel.border+foot)
        let sheet = picture.composited(over:CIImage(color:CIColor(red:0.965,green:0.955,blue:0.93)).cropped(to:paper))
        let rest = 1-(1-entered)*(1-entered)*(1-entered), scale = 1+0.16*(1-rest), turn = (angle+(angle < 0 ? -5 : 5)*(1-rest)) * .pi/180
        let placed = CGAffineTransform(translationX:-cell.midX,y:-cell.midY).concatenating(.init(scaleX:scale,y:scale))
            .concatenating(.init(rotationAngle:turn)).concatenating(.init(translationX:cell.midX,y:cell.midY))
        let shadow = CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0.5)).cropped(to:paper).transformed(by:placed)
            .transformed(by:.init(translationX:4+18*(1-rest),y:-9-26*(1-rest))).applyingGaussianBlur(sigma:11+12*(1-rest))
        func alpha(_ image:CIImage,_ weight:Double) -> CIImage {
            weight >= 1 ? image : image.applyingFilter("CIColorMatrix",parameters:["inputRVector":CIVector(x:weight,y:0,z:0,w:0),"inputGVector":CIVector(x:0,y:weight,z:0,w:0),
                "inputBVector":CIVector(x:0,y:0,z:weight,w:0),"inputAVector":CIVector(x:0,y:0,z:0,w:weight)])
        }
        let weight = min(1,entered*2.2)
        return alpha(sheet.transformed(by:placed),weight).composited(over:alpha(shadow,weight).composited(over:base))
    }
    /// `colour`: share of the colour, 0 is black and white (skin included).
    private static func grade(_ image:CIImage,color:MontagePlan.Color,exposureEV:Double = 0,saturation:Double = 1,colour:Double = 1) throws -> CIImage {
        let kernel = try gradeKernel.get()
        // A picture without colour keeps its greys.
        let tone = color.colourless == true ? nil : color.splitTone, warmth = color.colourless == true ? 0 : color.warmth
        func rgb(_ degrees: Double) -> CIVector {
            let c = CGColor(colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!,components: hue(degrees)+[1])!
            let v = c.components!
            return CIVector(x:v[0],y:v[1],z:v[2])
        }
        let settings: [Any] = [
            color.exposureEV+exposureEV,warmth,color.saturation*saturation*colour,color.contrast,color.skinProtection*colour,color.highlightRollOff,
            rgb(tone?.shadowHueDegrees ?? 0),rgb(tone?.highlightHueDegrees ?? 0),(tone?.strength ?? 0)*colour,tone?.luminancePivot ?? 0.5]
        guard let result = kernel.apply(extent:image.extent,arguments:[image]+settings) else {
            throw RenderError.operationUnavailable("Montage Color Policy failed")
        }
        return result
    }
    private static func faded(_ composed:CIImage,shot:MontagePlan.Shot,frame:Int64) -> CIImage {
        let local = Int(frame)-shot.startFrame
        var gain = shot.reveal?.light(at:local) ?? 1
        if let fade = shot.fadeOutFrames {
            let start = shot.endFrame-shot.startFrame-fade
            let u = min(1,max(0,Double(local-start)/Double(max(1,fade-1))))
            gain *= 1-u*u*(3-2*u)
        }
        guard gain < 1 else { return composed }
        return composed.applyingFilter("CIColorMatrix",parameters:[
            "inputRVector":CIVector(x:gain,y:0,z:0,w:0),
            "inputGVector":CIVector(x:0,y:gain,z:0,w:0),
            "inputBVector":CIVector(x:0,y:0,z:gain,w:0)])

    }
    private static func hue(_ degrees:Double) -> [CGFloat] {
        let h = degrees/60, x = 1-abs(h.truncatingRemainder(dividingBy:2)-1)
        let v: [Double]
        switch Int(h) {case 0:v=[1,x,0];case 1:v=[x,1,0];case 2:v=[0,1,x];case 3:v=[0,x,1];case 4:v=[x,0,1];default:v=[1,0,x]}
        return v.map { CGFloat($0) }
    }
    // Core Image's working space is linear sRGB. The analytic skin mask is deliberately
    // local and bounded; it makes no claim of face/person segmentation.
    static let gradeKernel: Result<CIColorKernel, Error> = Result {
        let source = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;
    using namespace coreimage;
    extern "C" {
    [[ stitchable ]] float4 montageGrade(sample_t s, float ev, float warmth, float sat, float contrast, float protect, float roll, float3 shadow, float3 highlight, float strength, float pivot) {
        float3 c = unpremultiply(s).rgb;
        float skin = smoothstep(0.0,0.08,c.r-c.b) * smoothstep(-0.02,0.04,c.r-c.g) * (1.0-smoothstep(0.15,0.4,c.r-c.g));
        float weight = 1.0-protect*skin;
        float3 exposed = c*exp2(ev);
        float3 warmed = exposed + float3(warmth*0.12,0.0,-warmth*0.12)*weight;
        float y = dot(warmed,float3(0.2126,0.7152,0.0722));
        float3 result = mix(float3(y),warmed,1.0+(sat-1.0)*weight);
        result = (result-float3(0.18))*contrast+float3(0.18);
        float3 tint = mix(shadow,highlight,smoothstep(0.0,2.0*pivot,y));
        result = mix(result,result*(0.5+tint),strength*weight);
        float3 high = max(float3(0.0),result-float3(0.8));
        result = result-high+high/(float3(1.0)+roll*high);
        return premultiply(float4(clamp(result,0.0,1.0),s.a));
    }
    }
    """
        guard let kernel = try CIKernel.kernels(withMetalString: source).first as? CIColorKernel else {
            throw RenderError.operationUnavailable("Montage linear-sRGB Metal color kernel unavailable")
        }
        return kernel
    }
}
