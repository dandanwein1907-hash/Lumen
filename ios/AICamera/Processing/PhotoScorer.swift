import CoreImage
import Foundation
import ImageIO
import Vision

/// Scores a captured still on focus, exposure, composition, lighting and (for people) the
/// moment: eyes open, faces toward camera, Vision's face capture quality.
struct PhotoScore: Codable, Equatable {
    var overall: Double
    var focus: Double
    var exposure: Double
    var composition: Double
    var lighting: Double
    var moment: Double?
    var notes: [String]

    var grade: String {
        switch overall {
        case 0.9...: "Excellent"
        case 0.78..<0.9: "Great"
        case 0.62..<0.78: "Good"
        case 0.45..<0.62: "Fair"
        default: "Needs work"
        }
    }
}

enum PhotoScorer {
    static let context = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB(), .cacheIntermediates: false])

    static func score(_ image: CIImage) -> PhotoScore {
        // Work on a ~768px grayscale proxy.
        let scale = 768 / max(image.extent.width, image.extent.height)
        let proxy = image.transformed(by: .init(scaleX: scale, y: scale))
        let w = Int(proxy.extent.width), h = Int(proxy.extent.height)
        var notes: [String] = []
        guard w > 16, h > 16 else { return PhotoScore(overall: 0, focus: 0, exposure: 0, composition: 0, lighting: 0, moment: nil, notes: []) }

        var gray = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        let mono = proxy.applyingFilter("CIPhotoEffectMono")
        gray.withUnsafeMutableBytes { buf in
            context.render(mono, toBitmap: buf.baseAddress!, rowBytes: w, bounds: CGRect(x: proxy.extent.minX, y: proxy.extent.minY, width: CGFloat(w), height: CGFloat(h)), format: .L8, colorSpace: cs)
        }

        // Exposure: histogram balance and clipping.
        var hist = [Int](repeating: 0, count: 256)
        for v in gray { hist[Int(v)] += 1 }
        let n = Double(gray.count)
        let mean = Double(gray.reduce(0) { $0 + Int($1) }) / n / 255
        let clipLow = Double(hist[0..<6].reduce(0, +)) / n
        let clipHigh = Double(hist[250...].reduce(0, +)) / n
        var exposure = 1 - min(1, abs(mean - 0.48) * 1.6) - min(0.5, clipHigh * 6) - min(0.4, clipLow * 4)
        exposure = max(0, exposure)
        if clipHigh > 0.04 { notes.append("Some highlights are clipped") }
        if mean < 0.22 { notes.append("Underexposed") } else if mean > 0.75 { notes.append("Bright / overexposed") }

        // Lighting: tonal spread (contrast) — flat or extreme contrast both score lower.
        var cum = 0, p5 = 0, p95 = 255
        for i in 0..<256 { cum += hist[i]; if Double(cum) < n * 0.05 { p5 = i }; if Double(cum) < n * 0.95 { p95 = i } }
        let spread = Double(p95 - p5) / 255
        let lighting = max(0, 1 - abs(spread - 0.72) * 1.8)
        if spread < 0.4 { notes.append("Flat lighting") }

        // Focus: Laplacian variance over the most detailed tile (subject is usually sharpest).
        let tiles = 4
        var bestVar = 0.0
        for ty in 0..<tiles {
            for tx in 0..<tiles {
                var s = 0.0, sq = 0.0, c = 0.0
                let x0 = max(1, tx * w / tiles), x1 = min(w - 1, (tx + 1) * w / tiles)
                let y0 = max(1, ty * h / tiles), y1 = min(h - 1, (ty + 1) * h / tiles)
                for y in stride(from: y0, to: y1, by: 2) {
                    for x in stride(from: x0, to: x1, by: 2) {
                        let i = y * w + x
                        let l = 4 * Double(gray[i]) - Double(gray[i - 1]) - Double(gray[i + 1]) - Double(gray[i - w]) - Double(gray[i + w])
                        s += l; sq += l * l; c += 1
                    }
                }
                if c > 0 { bestVar = max(bestVar, sq / c - (s / c) * (s / c)) }
            }
        }
        let focus = min(1, bestVar / 900)
        if focus < 0.35 { notes.append("Soft focus or motion blur") }

        // Composition: saliency centroid vs thirds/center, horizon level.
        var composition = 0.6
        let handler = VNImageRequestHandler(ciImage: proxy, options: [:])
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        let horizon = VNDetectHorizonRequest()
        let faces = VNDetectFaceCaptureQualityRequest()
        let landmarks = VNDetectFaceLandmarksRequest()
        try? handler.perform([saliency, horizon, faces, landmarks])
        if let obj = saliency.results?.first?.salientObjects?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
            let c = CGPoint(x: obj.boundingBox.midX, y: 1 - obj.boundingBox.midY)
            let anchors: [CGPoint] = [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1.0 / 3, y: 1.0 / 3), CGPoint(x: 2.0 / 3, y: 1.0 / 3),
                                      CGPoint(x: 1.0 / 3, y: 2.0 / 3), CGPoint(x: 2.0 / 3, y: 2.0 / 3)]
            let d = anchors.map { hypot($0.x - c.x, $0.y - c.y) }.min() ?? 0.3
            composition = max(0, 1 - Double(d) / 0.3)
            let b = obj.boundingBox
            if b.minX < 0.01 || b.maxX > 0.99 { composition -= 0.15; notes.append("Subject touches the edge") }
        }
        if let angle = horizon.results?.first?.angle {
            let deg = abs(Double(angle) * 180 / .pi)
            if deg > 1.5, deg < 20 { composition -= min(0.3, deg / 20); notes.append(String(format: "Horizon tilted %.1f°", deg)) }
        }
        composition = max(0, min(1, composition))

        // Moment: faces.
        var moment: Double?
        if let fq = faces.results, !fq.isEmpty {
            let q = fq.compactMap(\.faceCaptureQuality).map { Double($0) }
            let quality = q.isEmpty ? 0.5 : q.reduce(0, +) / Double(q.count)
            let lm = landmarks.results ?? []
            let closed = lm.filter { f in
                guard let l = f.landmarks?.leftEye?.normalizedPoints, let r = f.landmarks?.rightEye?.normalizedPoints else { return false }
                return (SceneAnalyzer.eyeOpenness(l) + SceneAnalyzer.eyeOpenness(r)) / 2 < 0.16
            }.count
            let away = lm.filter { abs(($0.yaw?.doubleValue ?? 0) * 180 / .pi) > 25 }.count
            moment = max(0, min(1, quality * 1.6 - Double(closed) * 0.35 - Double(away) * 0.1))
            if closed > 0 { notes.append(closed == 1 ? "Eyes closed" : "\(closed) people blinking") }
        }

        var weights: [(Double, Double)] = [(focus, 0.3), (exposure, 0.22), (composition, 0.2), (lighting, 0.13)]
        if let moment { weights.append((moment, 0.25)) }
        let overall = weights.reduce(0) { $0 + $1.0 * $1.1 } / weights.reduce(0) { $0 + $1.1 }
        return PhotoScore(overall: overall, focus: focus, exposure: exposure, composition: composition, lighting: lighting, moment: moment, notes: notes)
    }

    static func score(data: Data) -> PhotoScore? {
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        return score(img)
    }
}
