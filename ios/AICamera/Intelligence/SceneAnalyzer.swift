import AVFoundation
import CoreImage
import Vision

/// Real-time, on-device scene understanding. Runs Vision + pixel statistics on a background
/// queue, dropping frames while busy so the camera pipeline never stalls. Expensive requests
/// run on a staggered cadence to keep CPU/GPU (and battery) in check.
final class SceneAnalyzer: @unchecked Sendable {

    var onResult: (@Sendable (SceneAnalysis) -> Void)?
    /// Lower to save battery (e.g. while recording or when the thermal state is serious).
    var targetFPS: Double = 12

    private let queue = DispatchQueue(label: "ai.camera.analysis", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var lastProcess: TimeInterval = 0
    private var frameIndex = 0

    // Persistent requests (reused for performance).
    private let faceRequest: VNDetectFaceLandmarksRequest = {
        let r = VNDetectFaceLandmarksRequest()
        r.revision = VNDetectFaceLandmarksRequestRevision3
        return r
    }()
    private let humanRequest: VNDetectHumanRectanglesRequest = {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = false
        return r
    }()
    private let animalRequest = VNRecognizeAnimalsRequest()
    private let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
    private let classifyRequest = VNClassifyImageRequest()
    private let horizonRequest = VNDetectHorizonRequest()
    private let contourRequest: VNDetectContoursRequest = {
        let r = VNDetectContoursRequest()
        r.contrastAdjustment = 1.5
        r.maximumImageDimension = 256
        r.detectsDarkOnLight = true
        return r
    }()
    private let sequenceHandler = VNSequenceRequestHandler()

    // Cached slower results.
    private var cachedFaces: [DetectedSubject] = []
    private var cachedPeople: [DetectedSubject] = []
    private var cachedAnimals: [DetectedSubject] = []
    private var cachedSalient: [CGRect] = []
    private var cachedLabels: [(String, Float)] = []
    private var cachedHorizon: Double?
    private var cachedVanishing: CGPoint?
    private var previousGrid: [Float] = []
    private var sceneHistory: [SceneType] = []
    private var stableScene: SceneType = .generic
    private var lastPrimaryRect: CGRect?

    func reset() {
        queue.async {
            self.cachedFaces = []; self.cachedPeople = []; self.cachedAnimals = []
            self.cachedSalient = []; self.cachedLabels = []; self.cachedHorizon = nil
            self.sceneHistory = []; self.stableScene = .generic; self.previousGrid = []
        }
    }

    /// Called from the camera frame queue.
    func submit(_ sample: CMSampleBuffer, device: AVCaptureDevice) {
        let now = CACurrentMediaTime()
        lock.lock()
        if busy || now - lastProcess < 1.0 / targetFPS { lock.unlock(); return }
        busy = true
        lastProcess = now
        lock.unlock()

        let telemetry = Self.readTelemetry(device)
        let bv = Self.brightnessValue(sample)
        queue.async {
            defer { self.lock.withLock { self.busy = false } }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
            let result = self.analyze(pixelBuffer, telemetry: telemetry, brightness: bv, time: now)
            self.onResult?(result)
        }
    }

    // MARK: Analysis

    private func analyze(_ pb: CVPixelBuffer, telemetry: ExposureTelemetry, brightness: Double?, time: TimeInterval) -> SceneAnalysis {
        frameIndex &+= 1
        let i = frameIndex
        var requests: [VNRequest] = [faceRequest]
        if i % 2 == 0 { requests.append(humanRequest) }
        if i % 3 == 0 { requests.append(animalRequest) }
        if i % 3 == 1 { requests.append(saliencyRequest) }
        if i % 4 == 2 { requests.append(horizonRequest) }
        if i % 10 == 5 { requests.append(classifyRequest) }
        if i % 24 == 7 { requests.append(contourRequest) }

        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        try? handler.perform(requests)

        // Faces every frame (cheap with ANE); others refreshed when they ran.
        cachedFaces = (faceRequest.results ?? []).map(Self.subject(fromFace:))
        if requests.contains(where: { $0 === humanRequest }) {
            cachedPeople = (humanRequest.results ?? []).filter { $0.confidence > 0.5 }.map {
                DetectedSubject(kind: .person, rect: Self.flip($0.boundingBox), confidence: $0.confidence)
            }
        }
        if requests.contains(where: { $0 === animalRequest }) {
            cachedAnimals = (animalRequest.results ?? []).compactMap { obs in
                guard let label = obs.labels.first, label.confidence > 0.4 else { return nil }
                return DetectedSubject(kind: .animal(label.identifier), rect: Self.flip(obs.boundingBox), confidence: label.confidence)
            }
        }
        if requests.contains(where: { $0 === saliencyRequest }) {
            cachedSalient = (saliencyRequest.results?.first?.salientObjects ?? []).map { Self.flip($0.boundingBox) }
        }
        if requests.contains(where: { $0 === horizonRequest }) {
            cachedHorizon = horizonRequest.results?.first.map { Double($0.angle) * 180 / .pi }
        }
        if requests.contains(where: { $0 === classifyRequest }) {
            cachedLabels = (classifyRequest.results ?? []).filter { $0.confidence > 0.15 }.prefix(12).map { ($0.identifier, $0.confidence) }
        }
        if requests.contains(where: { $0 === contourRequest }), let obs = contourRequest.results?.first {
            cachedVanishing = Self.vanishingPoint(from: obs)
        }

        var a = SceneAnalysis()
        a.timestamp = time
        a.telemetry = telemetry
        a.brightnessValue = brightness
        a.horizonAngle = cachedHorizon
        a.labels = cachedLabels.map(\.0)
        a.salientRegions = cachedSalient
        a.vanishingPoint = cachedVanishing
        a.bufferAspect = CGFloat(CVPixelBufferGetWidth(pb)) / CGFloat(max(1, CVPixelBufferGetHeight(pb)))

        // People rectangles that already contain a face are redundant for display.
        let people = cachedPeople.filter { p in !cachedFaces.contains { p.rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) } || cachedFaces.count > 1 }
        a.subjects = cachedFaces + people + cachedAnimals
        a.primary = choosePrimary(faces: cachedFaces, people: cachedPeople, animals: cachedAnimals, salient: cachedSalient)
        lastPrimaryRect = a.primary?.rect

        let stats = PixelStats.compute(pb, subject: a.primary?.rect, previousGrid: previousGrid)
        previousGrid = stats.grid
        a.luma = stats.luma
        a.sharpness = stats.sharpness
        a.frameMotion = stats.motion
        a.symmetry = stats.symmetry
        a.clutter = stats.clutter
        a.subjectLuma = stats.subjectLuma

        let (raw, conf) = classify(a)
        a.sceneType = stabilize(raw)
        a.sceneConfidence = conf
        return a
    }

    private func choosePrimary(faces: [DetectedSubject], people: [DetectedSubject], animals: [DetectedSubject], salient: [CGRect]) -> DetectedSubject? {
        func area(_ r: CGRect) -> CGFloat { r.width * r.height }
        func centrality(_ r: CGRect) -> CGFloat { 1 - min(1, hypot(r.midX - 0.5, r.midY - 0.5) * 1.4) }
        if faces.count > 1 {
            // Group: union of faces acts as the subject.
            let union = faces.dropFirst().reduce(faces[0].rect) { $0.union($1.rect) }
            return DetectedSubject(kind: .face, rect: union, confidence: faces.map(\.confidence).max() ?? 1)
        }
        if let f = faces.max(by: { area($0.rect) * (0.5 + centrality($0.rect)) < area($1.rect) * (0.5 + centrality($1.rect)) }) {
            return f
        }
        if let a = animals.max(by: { area($0.rect) < area($1.rect) }) { return a }
        if let p = people.max(by: { area($0.rect) < area($1.rect) }) { return p }
        if let s = salient.max(by: { area($0) * (0.5 + centrality($0)) < area($1) * (0.5 + centrality($1)) }), area(s) < 0.85 {
            return DetectedSubject(kind: .salient, rect: s, confidence: 0.6)
        }
        return nil
    }

    // MARK: Scene classification

    private static let keywords: [SceneType: [String]] = [
        .food: ["food", "dish", "dessert", "meal", "pizza", "burger", "sandwich", "salad", "sushi", "cake", "bread", "pastry",
                "fruit", "vegetable", "breakfast", "coffee", "drink", "cocktail", "soup", "noodle", "pasta", "steak", "cookie", "baked"],
        .sunset: ["sunset", "sunrise", "dusk", "twilight"],
        .landscape: ["mountain", "beach", "ocean", "sea", "lake", "forest", "field", "landscape", "desert", "waterfall", "river",
                     "hill", "canyon", "shore", "coast", "snow", "valley", "meadow", "glacier", "sky", "cloud", "outdoor"],
        .architecture: ["building", "structure", "architecture", "skyscraper", "bridge", "church", "cathedral", "tower",
                        "cityscape", "monument", "castle", "temple", "interior_room", "house", "street"],
        .night: ["night", "fireworks", "aurora", "star", "moon"],
        .macro: ["flower", "insect", "macro", "blossom", "leaf", "butterfly", "bee"],
        .document: ["document", "printed_page", "text", "receipt", "paper", "screenshot", "whiteboard", "sign"],
        .pet: ["dog", "cat", "puppy", "kitten", "pet", "bird", "animal", "horse"],
    ]

    private func labelScore(_ type: SceneType) -> Float {
        guard let words = Self.keywords[type] else { return 0 }
        return cachedLabels.reduce(0) { acc, l in words.contains { l.0.lowercased().contains($0) } ? acc + l.1 : acc }
    }

    private func classify(_ a: SceneAnalysis) -> (SceneType, Double) {
        let faces = a.faces
        let bigFace = faces.contains { $0.rect.height > 0.05 }
        if faces.count >= 3 || a.people.count >= 3 { return (.group, 0.9) }
        if bigFace { return (faces.count == 2 ? .group : .portrait, 0.9) }
        if !a.animals.isEmpty { return (a.frameMotion > 0.08 ? .action : .pet, 0.85) }
        if let p = a.people.first, p.rect.height > 0.3 { return (a.frameMotion > 0.1 ? .action : .portrait, 0.7) }

        let lensPos = a.telemetry.lensPosition
        if lensPos > 0, lensPos < 0.08, (a.primary.map { $0.rect.width * $0.rect.height } ?? 0) > 0.1 { return (.macro, 0.75) }

        let food = labelScore(.food), sunset = labelScore(.sunset), land = labelScore(.landscape)
        let arch = labelScore(.architecture), night = labelScore(.night), macro = labelScore(.macro), doc = labelScore(.document)
        let pet = labelScore(.pet)

        if food > 0.35 { return (.food, Double(food)) }
        if sunset > 0.25 || (a.luma.topCr > 0.56 && a.luma.topCb < 0.47 && a.luma.topMean > a.luma.bottomMean + 0.1 && (a.brightnessValue ?? 5) < 6) {
            return (.sunset, Double(max(sunset, 0.5)))
        }
        if a.isVeryDark || night > 0.3 { return (.night, 0.8) }
        if pet > 0.4 { return (.pet, Double(pet)) }
        if macro > 0.4, lensPos < 0.3 { return (.macro, Double(macro)) }
        if doc > 0.4 { return (.document, Double(doc)) }
        if arch > 0.35, arch >= land { return (.architecture, Double(arch)) }
        if land > 0.35 || (a.horizonAngle != nil && a.primary == nil) { return (.landscape, Double(max(land, 0.5))) }
        if a.frameMotion > 0.15, a.primary != nil { return (.action, 0.5) }
        if a.isLowLight { return (.night, 0.6) }
        return (.generic, 0.3)
    }

    /// Majority vote with hysteresis so the scene (and everything downstream) doesn't flicker.
    private func stabilize(_ raw: SceneType) -> SceneType {
        sceneHistory.append(raw)
        if sceneHistory.count > 10 { sceneHistory.removeFirst() }
        var counts: [SceneType: Int] = [:]
        sceneHistory.forEach { counts[$0, default: 0] += 1 }
        if let top = counts.max(by: { $0.value < $1.value }), top.key != stableScene,
           top.value >= 6 || (sceneHistory.count < 6 && top.value >= 3) {
            stableScene = top.key
        }
        return stableScene
    }

    // MARK: Helpers

    /// Vision: normalized, origin bottom-left → ours: origin top-left.
    static func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    private static func subject(fromFace f: VNFaceObservation) -> DetectedSubject {
        var s = DetectedSubject(kind: .face, rect: flip(f.boundingBox), confidence: f.confidence)
        s.roll = f.roll.map { $0.doubleValue * 180 / .pi }
        s.yaw = f.yaw.map { $0.doubleValue * 180 / .pi }
        if let yaw = s.yaw { s.lookingAtCamera = abs(yaw) < 22 }
        if let l = f.landmarks?.leftEye, let r = f.landmarks?.rightEye {
            let open = [eyeOpenness(l.normalizedPoints), eyeOpenness(r.normalizedPoints)]
            s.eyesOpen = (open[0] + open[1]) / 2 > 0.16
        }
        return s
    }

    /// Height/width of the eye contour; ~0.3 open, < 0.15 closed.
    static func eyeOpenness(_ pts: [CGPoint]) -> Double {
        guard let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max(), maxX > minX else { return 1 }
        return Double((maxY - minY) / (maxX - minX))
    }

    /// Estimates a vanishing point from long, diagonal contour segments (leading lines).
    private static func vanishingPoint(from obs: VNContoursObservation) -> CGPoint? {
        var segments: [(SIMD2<Float>, SIMD2<Float>)] = []
        for idx in 0..<min(obs.contourCount, 300) {
            guard let c = try? obs.contour(at: idx), c.pointCount > 8,
                  let poly = try? c.polygonApproximation(epsilon: 0.01) else { continue }
            let p = poly.normalizedPoints
            guard p.count >= 2 else { continue }
            for k in 0..<(p.count - 1) {
                let a = p[k], b = p[k + 1]
                let d = b - a
                let len = (d * d).sum().squareRoot()
                guard len > 0.12 else { continue }
                let ang = abs(atan2(d.y, d.x) * 180 / .pi).truncatingRemainder(dividingBy: 180)
                guard (15...75).contains(ang) || (105...165).contains(ang) else { continue }
                segments.append((a, b))
            }
        }
        guard segments.count >= 3 else { return nil }
        var xs: [Float] = [], ys: [Float] = []
        for i in 0..<segments.count {
            for j in (i + 1)..<segments.count {
                let (p1, p2) = segments[i], (p3, p4) = segments[j]
                let d = (p1.x - p2.x) * (p3.y - p4.y) - (p1.y - p2.y) * (p3.x - p4.x)
                guard abs(d) > 1e-4 else { continue }
                let t = ((p1.x - p3.x) * (p3.y - p4.y) - (p1.y - p3.y) * (p3.x - p4.x)) / d
                let x = p1.x + t * (p2.x - p1.x), y = p1.y + t * (p2.y - p1.y)
                if (-0.1...1.1).contains(x), (-0.1...1.1).contains(y) { xs.append(x); ys.append(y) }
            }
        }
        guard xs.count >= 3 else { return nil }
        xs.sort(); ys.sort()
        let mx = xs[xs.count / 2], my = ys[ys.count / 2]
        // Require agreement: at least 40% of intersections within 0.15 of the median.
        let near = zip(xs, ys).filter { abs($0.0 - mx) < 0.15 && abs($0.1 - my) < 0.15 }.count
        guard Double(near) / Double(xs.count) > 0.4 else { return nil }
        return CGPoint(x: CGFloat(mx), y: CGFloat(1 - my))
    }

    static func readTelemetry(_ d: AVCaptureDevice) -> ExposureTelemetry {
        var t = ExposureTelemetry()
        t.iso = d.iso
        t.shutterSeconds = d.exposureDuration.seconds
        t.exposureTargetOffset = d.exposureTargetOffset
        t.exposureBias = d.exposureTargetBias
        t.lensPosition = d.lensPosition
        let g = d.deviceWhiteBalanceGains
        if g.redGain >= 1, g.greenGain >= 1, g.blueGain >= 1 {
            let tt = d.temperatureAndTintValues(for: g)
            t.colorTemperature = tt.temperature
            t.tint = tt.tint
        }
        t.zoom = d.videoZoomFactor
        if d.isVirtualDevice {
            let types = d.constituentDevices.map(\.deviceType)
            var wide: CGFloat = 1
            if types.first == .builtInUltraWideCamera, let f = d.virtualDeviceSwitchOverVideoZoomFactors.first { wide = CGFloat(truncating: f) }
            t.displayZoom = d.videoZoomFactor / wide
            switch d.activePrimaryConstituent?.deviceType {
            case .builtInUltraWideCamera?: t.activeLens = .ultraWide
            case .builtInTelephotoCamera?: t.activeLens = .telephoto
            default: t.activeLens = .wide
            }
        } else {
            t.displayZoom = d.videoZoomFactor
        }
        return t
    }

    static func brightnessValue(_ sample: CMSampleBuffer) -> Double? {
        guard let attachments = CMCopyDictionaryOfAttachments(allocator: nil, target: sample, attachmentMode: kCMAttachmentMode_ShouldPropagate) as? [String: Any],
              let exif = attachments[kCGImagePropertyExifDictionary as String] as? [String: Any] else { return nil }
        return exif[kCGImagePropertyExifBrightnessValue as String] as? Double
    }
}

// MARK: - Pixel statistics (CPU, subsampled; ~1ms per frame)

struct PixelStats {
    var luma = LumaStats()
    var sharpness: Double = 0
    var motion: Double = 0
    var symmetry: Double = 0
    var clutter: Double = 0
    var subjectLuma: Double?
    var grid: [Float] = []

    static let gw = 24, gh = 32

    static func compute(_ pb: CVPixelBuffer, subject: CGRect?, previousGrid: [Float]) -> PixelStats {
        var s = PixelStats()
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else { return s }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cw = CVPixelBufferGetWidthOfPlane(pb, 1), ch = CVPixelBufferGetHeightOfPlane(pb, 1)

        // Luma grid + histogram.
        var grid = [Float](repeating: 0, count: gw * gh)
        var counts = [Int](repeating: 0, count: gw * gh)
        var sum = 0, n = 0, dark = 0, bright = 0, topSum = 0, topN = 0, botSum = 0, botN = 0
        let step = max(4, min(w, h) / 160)
        var y = 0
        while y < h {
            let row = yBase + y * stride
            let gy = min(gh - 1, y * gh / h)
            var x = 0
            while x < w {
                let v = Int(row[x])
                sum += v; n += 1
                if v < 10 { dark += 1 } else if v > 245 { bright += 1 }
                if y < h / 3 { topSum += v; topN += 1 } else if y > 2 * h / 3 { botSum += v; botN += 1 }
                let gi = gy * gw + min(gw - 1, x * gw / w)
                grid[gi] += Float(v); counts[gi] += 1
                x += step
            }
            y += step
        }
        for i in 0..<grid.count where counts[i] > 0 { grid[i] /= Float(counts[i]) * 255 }
        s.grid = grid
        let nn = Double(max(1, n))
        s.luma.mean = Double(sum) / nn / 255
        s.luma.shadowClip = Double(dark) / nn
        s.luma.highlightClip = Double(bright) / nn
        s.luma.topMean = Double(topSum) / Double(max(1, topN)) / 255
        s.luma.bottomMean = Double(botSum) / Double(max(1, botN)) / 255

        // Chroma of top half.
        var cbSum = 0, crSum = 0, cn = 0
        var cy = 0
        while cy < ch / 2 {
            let row = cBase + cy * cStride
            var cx = 0
            while cx < cw {
                cbSum += Int(row[cx * 2]); crSum += Int(row[cx * 2 + 1]); cn += 1
                cx += 8
            }
            cy += 8
        }
        s.luma.topCb = Double(cbSum) / Double(max(1, cn)) / 255
        s.luma.topCr = Double(crSum) / Double(max(1, cn)) / 255

        // Sharpness: Laplacian variance in a patch around the subject (or center).
        let focus = subject ?? CGRect(x: 0.35, y: 0.35, width: 0.3, height: 0.3)
        let px0 = max(1, Int(focus.midX * CGFloat(w)) - 100), py0 = max(1, Int(focus.midY * CGFloat(h)) - 100)
        let px1 = min(w - 2, px0 + 200), py1 = min(h - 2, py0 + 200)
        var lsum = 0.0, lsq = 0.0, ln = 0.0
        if px1 > px0, py1 > py0 {
            for yy in Swift.stride(from: py0, to: py1, by: 2) {
                let r0 = yBase + (yy - 1) * stride, r1 = yBase + yy * stride, r2 = yBase + (yy + 1) * stride
                for xx in Swift.stride(from: px0, to: px1, by: 2) {
                    let lap = Double(4 * Int(r1[xx]) - Int(r1[xx - 1]) - Int(r1[xx + 1]) - Int(r0[xx]) - Int(r2[xx]))
                    lsum += lap; lsq += lap * lap; ln += 1
                }
            }
        }
        if ln > 0 { let m = lsum / ln; s.sharpness = min(1, (lsq / ln - m * m) / 1500) }

        // Motion (frame difference), symmetry, clutter, subject brightness.
        if previousGrid.count == grid.count {
            s.motion = Double(zip(grid, previousGrid).reduce(0) { $0 + abs($1.0 - $1.1) }) / Double(grid.count) * 4
        }
        var symDiff: Float = 0
        for gy in 0..<gh { for gx in 0..<(gw / 2) { symDiff += abs(grid[gy * gw + gx] - grid[gy * gw + (gw - 1 - gx)]) } }
        s.symmetry = Double(max(0, 1 - symDiff / Float(gh * gw / 2) * 5))

        var edge: Float = 0, en: Float = 0, subjSum: Float = 0, subjN: Float = 0
        for gy in 1..<gh { for gx in 1..<gw {
            let cx = (CGFloat(gx) + 0.5) / CGFloat(gw), cyN = (CGFloat(gy) + 0.5) / CGFloat(gh)
            let v = grid[gy * gw + gx]
            if let subject, subject.insetBy(dx: -0.03, dy: -0.03).contains(CGPoint(x: cx, y: cyN)) {
                subjSum += v; subjN += 1
            } else {
                edge += abs(v - grid[gy * gw + gx - 1]) + abs(v - grid[(gy - 1) * gw + gx]); en += 1
            }
        }}
        s.clutter = en > 0 ? Double(min(1, edge / en * 6)) : 0

        // Sky/ground boundary: strongest sustained vertical luminance step.
        var rows = [Float](repeating: 0, count: gh)
        for gy in 0..<gh { for gx in 0..<gw { rows[gy] += grid[gy * gw + gx] }; rows[gy] /= Float(gw) }
        var bestStep: Float = 0, bestRow = -1
        for gy in 3..<(gh - 3) {
            let above = (rows[gy - 3] + rows[gy - 2] + rows[gy - 1]) / 3
            let below = (rows[gy] + rows[gy + 1] + rows[gy + 2]) / 3
            if above - below > bestStep { bestStep = above - below; bestRow = gy }
        }
        if bestStep > 0.1, bestRow > 0 { s.luma.horizonY = Double(bestRow) / Double(gh) }
        if subjN > 0 { s.subjectLuma = Double(subjSum / subjN) }
        return s
    }
}
