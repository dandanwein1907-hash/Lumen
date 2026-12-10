import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal
import UIKit
import Vision

struct EnhancementOptions: Codable, Equatable {
    var style: PhotoStyle = .natural
    var lighting = true          // exposure, dynamic range, highlight/shadow recovery
    var whiteBalance = true
    var denoise = true
    var sharpen = true
    var straighten = true        // horizon / perspective level
    var smartCrop = false
    var reduceDistractions = false
    var portraitBlur = false
    var strength: Double = 1.0

    static func defaults(for style: PhotoStyle) -> EnhancementOptions {
        var o = EnhancementOptions(style: style)
        if style == .minimal { o.whiteBalance = false; o.sharpen = false; o.straighten = false }
        return o
    }
}

/// Natural, restrained computational enhancement on the GPU (Core Image on Metal).
/// Principles: never invent detail, never smooth skin, protect skin hue from grading,
/// keep corrections small and proportional to what the analysis actually measured.
final class EnhancementEngine: @unchecked Sendable {
    static let shared = EnhancementEngine()

    let context: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                                                          .cacheIntermediates: false])
        }
        return CIContext()
    }()

    struct Stats {
        var mean: Double = 0.5
        var clipLow: Double = 0
        var clipHigh: Double = 0
        var avgR: Double = 0.5, avgG: Double = 0.5, avgB: Double = 0.5
    }

    // MARK: Public

    func enhance(data: Data, options: EnhancementOptions, scene: SceneType?) -> CIImage? {
        guard let input = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let matte = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true, .applyOrientationProperty: true])
        return enhance(input, matte: matte, options: options, scene: scene)
    }

    func enhance(_ input: CIImage, matte: CIImage?, options o: EnhancementOptions, scene: SceneType?) -> CIImage {
        let extent = input.extent
        let k = max(0, min(1.5, o.strength))
        let stats = measure(input)
        let iso = (input.properties[kCGImagePropertyExifDictionary as String] as? [String: Any])?[kCGImagePropertyExifISOSpeedRatings as String] as? [Int]
        let peopleMask = needsPersonMask(o) || o.style != .minimal ? personMask(for: input, matte: matte) : nil

        var img = input

        // 1. Noise (before any sharpening/contrast). Proportional to ISO.
        if o.denoise, let isoV = iso?.first, isoV >= 200 {
            let level = isoV < 800 ? 0.01 : isoV < 2000 ? 0.02 : 0.03
            let nr = CIFilter.noiseReduction()
            nr.inputImage = img
            nr.noiseLevel = Float(level * k)
            nr.sharpness = 0.4
            img = nr.outputImage?.cropped(to: extent) ?? img
        }

        // 2. White balance: gray-world on mid-tones, half-strength, capped, skipped for warm scenes.
        if o.whiteBalance, scene != .sunset, o.style != .minimal {
            let g = (stats.avgR + stats.avgG + stats.avgB) / 3
            func gain(_ c: Double) -> CGFloat { CGFloat(1 + max(-0.06, min(0.06, (g / max(c, 0.01) - 1) * 0.5 * k))) }
            let m = CIFilter.colorMatrix()
            m.inputImage = img
            m.rVector = CIVector(x: gain(stats.avgR), y: 0, z: 0, w: 0)
            m.gVector = CIVector(x: 0, y: gain(stats.avgG), z: 0, w: 0)
            m.bVector = CIVector(x: 0, y: 0, z: gain(stats.avgB), w: 0)
            img = m.outputImage ?? img
        }

        // 3. Lighting & dynamic range.
        if o.lighting {
            var ev = 0.0
            if stats.mean < 0.33 { ev = min(0.7, log2(0.42 / max(stats.mean, 0.05)) * 0.6) }
            else if stats.mean > 0.68, stats.clipHigh < 0.02 { ev = -0.25 }
            if scene == .night { ev = min(ev, 0.3) }           // keep night looking like night
            if scene == .sunset { ev = min(ev, 0) }
            if abs(ev) > 0.05 {
                let e = CIFilter.exposureAdjust(); e.inputImage = img; e.ev = Float(ev * k); img = e.outputImage ?? img
            }
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = img
            hs.highlightAmount = Float(1 - (stats.clipHigh > 0.01 ? 0.35 : 0.12) * k)
            hs.shadowAmount = Float((stats.clipLow > 0.02 || stats.mean < 0.4 ? 0.35 : 0.12) * k)
            hs.radius = Float(max(extent.width, extent.height) / 400)
            img = hs.outputImage ?? img
        }

        let base = img

        // 4. Style grade.
        var styled = grade(img, style: o.style, k: k)

        // 5. Sharpen (luminance only, modest; never on skin at full strength).
        if o.sharpen {
            let amount = (o.style == .professional ? 0.55 : 0.35) * k
            styled = sharpen(styled, amount: amount, extent: extent)
        }

        // 6. Skin protection: pull people back toward the ungraded, lightly sharpened base.
        if let peopleMask, o.style != .minimal {
            let skinBase = o.sharpen ? sharpen(base, amount: 0.15 * k, extent: extent) : base
            let mask = scaleMask(peopleMask, by: 0.55)
            styled = blend(top: skinBase, bottom: styled, mask: mask, extent: extent)
        }
        img = styled

        // 7. Background: distraction reduction / portrait blur.
        if o.reduceDistractions || o.portraitBlur, let subjectMask = peopleMask ?? saliencyMask(for: input) {
            let bgMask = invert(subjectMask)
            if o.portraitBlur {
                let radius = Float(max(extent.width, extent.height) / 220)
                let blur = CIFilter.maskedVariableBlur()
                blur.inputImage = img.clampedToExtent()
                blur.mask = bgMask
                blur.radius = radius
                img = blur.outputImage?.cropped(to: extent) ?? img
            }
            if o.reduceDistractions {
                let calm = CIFilter.colorControls()
                calm.inputImage = img
                calm.saturation = 0.82
                calm.brightness = -0.03
                let soft = (calm.outputImage ?? img).applyingGaussianBlur(sigma: Double(max(extent.width, extent.height) / 1500)).cropped(to: extent)
                img = blend(top: soft, bottom: img, mask: scaleMask(bgMask, by: 0.7), extent: extent)
            }
        }

        // 8. Geometry: straighten horizon, then intelligent crop.
        if o.straighten, let angle = horizonAngle(input), abs(angle) > 0.4 * .pi / 180, abs(angle) < 8 * .pi / 180 {
            let s = CIFilter.straighten()
            s.inputImage = img
            s.angle = Float(-angle)
            img = s.outputImage?.cropped(to: extent) ?? img
        }
        if o.smartCrop, let crop = smartCropRect(for: img) {
            img = img.cropped(to: crop)
        }

        img = img.cropped(to: img.extent.intersection(extent.insetBy(dx: -1, dy: -1)))
        var props = input.properties
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        return img.settingProperties(props)
    }

    func encodeHEIF(_ image: CIImage, quality: Double = 0.9) -> Data? {
        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let opts = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]
        return context.heifRepresentation(of: image, format: .RGBA8, colorSpace: cs, options: opts)
            ?? context.jpegRepresentation(of: image, colorSpace: cs, options: opts)
    }

    func thumbnail(_ image: CIImage, maxPixel: CGFloat) -> UIImage? {
        let s = min(1, maxPixel / max(image.extent.width, image.extent.height))
        let t = image.transformed(by: .init(scaleX: s, y: s))
        guard let cg = context.createCGImage(t, from: t.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Pieces

    private func needsPersonMask(_ o: EnhancementOptions) -> Bool { o.portraitBlur || o.reduceDistractions }

    private func grade(_ img: CIImage, style: PhotoStyle, k: Double) -> CIImage {
        switch style {
        case .minimal:
            return img
        case .natural:
            return vibrance(contrast(img, 1 + 0.02 * k), 0.12 * k)
        case .vibrant:
            let v = vibrance(img, 0.35 * k)
            let c = CIFilter.colorControls(); c.inputImage = v; c.saturation = Float(1 + 0.04 * k); c.contrast = Float(1 + 0.05 * k)
            return c.outputImage ?? v
        case .professional:
            let curve = CIFilter.toneCurve()
            curve.inputImage = img
            curve.point0 = CGPoint(x: 0, y: 0)
            curve.point1 = CGPoint(x: 0.25, y: 0.25 - 0.02 * k)
            curve.point2 = CGPoint(x: 0.5, y: 0.5)
            curve.point3 = CGPoint(x: 0.75, y: 0.75 + 0.02 * k)
            curve.point4 = CGPoint(x: 1, y: 1)
            return vibrance(curve.outputImage ?? img, 0.08 * k)
        case .cinematic:
            let curve = CIFilter.toneCurve()
            curve.inputImage = img
            curve.point0 = CGPoint(x: 0, y: 0.04 * k)
            curve.point1 = CGPoint(x: 0.25, y: 0.23)
            curve.point2 = CGPoint(x: 0.5, y: 0.5)
            curve.point3 = CGPoint(x: 0.75, y: 0.77)
            curve.point4 = CGPoint(x: 1, y: 1 - 0.03 * k)
            let toned = curve.outputImage ?? img
            let c = CIFilter.colorControls(); c.inputImage = toned; c.saturation = Float(1 - 0.08 * k)
            let desat = c.outputImage ?? toned
            // Split tone: warm highlights, teal shadows, blended by luminance.
            let warm = temperature(desat, from: 6500, to: 6500 - 700 * k)
            let cool = temperature(desat, from: 6500, to: 6500 + 600 * k)
            let lum = desat.applyingFilter("CIPhotoEffectMono")
            return blend(top: warm, bottom: cool, mask: lum, extent: img.extent)
        }
    }

    private func vibrance(_ img: CIImage, _ amount: Double) -> CIImage {
        let v = CIFilter.vibrance(); v.inputImage = img; v.amount = Float(amount); return v.outputImage ?? img
    }

    private func contrast(_ img: CIImage, _ c: Double) -> CIImage {
        let f = CIFilter.colorControls(); f.inputImage = img; f.contrast = Float(c); return f.outputImage ?? img
    }

    private func temperature(_ img: CIImage, from: Double, to: Double) -> CIImage {
        let t = CIFilter.temperatureAndTint()
        t.inputImage = img
        t.neutral = CIVector(x: CGFloat(from), y: 0)
        t.targetNeutral = CIVector(x: CGFloat(to), y: 0)
        return t.outputImage ?? img
    }

    private func sharpen(_ img: CIImage, amount: Double, extent: CGRect) -> CIImage {
        let s = CIFilter.sharpenLuminance()
        s.inputImage = img
        s.sharpness = Float(amount)
        s.radius = Float(max(1.2, max(extent.width, extent.height) / 2800))
        return s.outputImage?.cropped(to: extent) ?? img
    }

    private func blend(top: CIImage, bottom: CIImage, mask: CIImage, extent: CGRect) -> CIImage {
        let b = CIFilter.blendWithMask()
        b.inputImage = top
        b.backgroundImage = bottom
        b.maskImage = mask
        return b.outputImage?.cropped(to: extent) ?? bottom
    }

    private func invert(_ mask: CIImage) -> CIImage { mask.applyingFilter("CIColorInvert") }

    private func scaleMask(_ mask: CIImage, by f: Double) -> CIImage {
        let m = CIFilter.colorMatrix()
        m.inputImage = mask
        m.rVector = CIVector(x: CGFloat(f), y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: CGFloat(f), z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: CGFloat(f), w: 0)
        return m.outputImage ?? mask
    }

    /// Prefer the camera's own portrait-effects matte; fall back to Vision person segmentation.
    func personMask(for image: CIImage, matte: CIImage?) -> CIImage? {
        if let matte { return resize(matte, to: image.extent) }
        let faces = VNDetectFaceRectanglesRequest()
        let proxy = downscale(image, to: 512)
        try? VNImageRequestHandler(ciImage: proxy).perform([faces])
        guard !(faces.results ?? []).isEmpty else { return nil }
        let seg = VNGeneratePersonSegmentationRequest()
        seg.qualityLevel = .balanced
        seg.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? VNImageRequestHandler(ciImage: image).perform([seg])
        guard let pb = seg.results?.first?.pixelBuffer else { return nil }
        return resize(CIImage(cvPixelBuffer: pb), to: image.extent).applyingGaussianBlur(sigma: 2).cropped(to: image.extent)
    }

    private func saliencyMask(for image: CIImage) -> CIImage? {
        let req = VNGenerateObjectnessBasedSaliencyImageRequest()
        try? VNImageRequestHandler(ciImage: downscale(image, to: 768)).perform([req])
        guard let pb = req.results?.first?.pixelBuffer else { return nil }
        return resize(CIImage(cvPixelBuffer: pb), to: image.extent).applyingGaussianBlur(sigma: 8).cropped(to: image.extent)
    }

    private func horizonAngle(_ image: CIImage) -> Double? {
        let req = VNDetectHorizonRequest()
        try? VNImageRequestHandler(ciImage: downscale(image, to: 768)).perform([req])
        return req.results?.first.map { Double($0.angle) }
    }

    /// Crops ≤15% to put the salient subject on a thirds point, keeping aspect ratio and never cutting the subject.
    func smartCropRect(for image: CIImage) -> CGRect? {
        let req = VNGenerateAttentionBasedSaliencyImageRequest()
        try? VNImageRequestHandler(ciImage: downscale(image, to: 768)).perform([req])
        guard let objs = req.results?.first?.salientObjects, !objs.isEmpty else { return nil }
        let union = objs.dropFirst().reduce(objs[0].boundingBox) { $0.union($1.boundingBox) } // normalized, bottom-left origin
        let e = image.extent
        let subject = CGRect(x: e.minX + union.minX * e.width, y: e.minY + union.minY * e.height,
                             width: union.width * e.width, height: union.height * e.height)
        let scale: CGFloat = 0.88
        let cw = e.width * scale, ch = e.height * scale
        guard subject.width < cw * 0.9, subject.height < ch * 0.9 else { return nil }
        let cx = subject.midX, cy = subject.midY
        // Place subject on nearest third of the crop.
        let fx: CGFloat = (cx - e.minX) / e.width < 0.5 ? 1.0 / 3 : 2.0 / 3
        let fy: CGFloat = (cy - e.minY) / e.height < 0.5 ? 1.0 / 3 : 2.0 / 3
        var x = cx - cw * fx, y = cy - ch * fy
        x = min(max(x, e.minX), e.maxX - cw)
        y = min(max(y, e.minY), e.maxY - ch)
        let crop = CGRect(x: x, y: y, width: cw, height: ch)
        guard crop.contains(subject.insetBy(dx: -subject.width * 0.05, dy: -subject.height * 0.05)) else { return nil }
        return crop.integral
    }

    private func measure(_ image: CIImage) -> Stats {
        let proxy = downscale(image, to: 256)
        let w = Int(proxy.extent.width), h = Int(proxy.extent.height)
        guard w > 0, h > 0 else { return Stats() }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { buf in
            context.render(proxy, toBitmap: buf.baseAddress!, rowBytes: w * 4, bounds: proxy.extent, format: .RGBA8,
                           colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        var s = Stats()
        var lumSum = 0.0, low = 0, high = 0, r = 0.0, g = 0.0, b = 0.0, mid = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let R = Double(px[i]) / 255, G = Double(px[i + 1]) / 255, B = Double(px[i + 2]) / 255
            let L = 0.2126 * R + 0.7152 * G + 0.0722 * B
            lumSum += L
            if L < 0.02 { low += 1 } else if L > 0.98 { high += 1 }
            if L > 0.15, L < 0.85 { r += R; g += G; b += B; mid += 1 }
        }
        let n = Double(w * h)
        s.mean = lumSum / n
        s.clipLow = Double(low) / n
        s.clipHigh = Double(high) / n
        if mid > 0 { s.avgR = r / mid; s.avgG = g / mid; s.avgB = b / mid }
        return s
    }

    private func downscale(_ image: CIImage, to maxPixel: CGFloat) -> CIImage {
        let s = min(1, maxPixel / max(image.extent.width, image.extent.height))
        let t = image.transformed(by: .init(scaleX: s, y: s))
        return t.transformed(by: .init(translationX: -t.extent.minX, y: -t.extent.minY))
    }

    private func resize(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let sx = extent.width / mask.extent.width, sy = extent.height / mask.extent.height
        return mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY)
            .concatenating(.init(scaleX: sx, y: sy))
            .concatenating(.init(translationX: extent.minX, y: extent.minY)))
    }
}
