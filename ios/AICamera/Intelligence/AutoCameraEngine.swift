import AVFoundation
import CoreGraphics
import Foundation

/// The "camera expert": decides lens, zoom, exposure bias, white balance, shutter strategy,
/// capture quality and video frame rate from the live analysis. Every decision has hysteresis
/// and cooldowns so the camera never hunts, and manual overrides always win.
final class AutoCameraEngine {

    struct Input {
        var analysis: SceneAnalysis
        var mode: ShootingMode
        var capabilities: HardwareCapabilities
        var overrides: ManualOverrides
        var settings: AppSettings
        var isRecording: Bool
        var directorActive: Bool
        var isFront: Bool
        var shake: Double
    }

    struct ZoomSuggestion: Equatable {
        var stop: LensStop
        var reason: String
        var auto: Bool
    }

    struct Decision {
        var zoom: ZoomSuggestion?
        var exposureBias: Float?
        var whiteBalanceKelvin: Float??   // .some(nil) => return to auto
        var pointOfInterest: CGPoint?      // normalized display space
        var shutterPriority: Double?       // seconds, for action
        var recommendedMode: ShootingMode?
        var videoFPS: Double?
        var hdrActive = false
        var status: String = "Analyzing scene"
        var notes: [String] = []
    }

    // State for hysteresis.
    private var lastZoomChange: TimeInterval = 0
    private var lastUserZoom: TimeInterval = -100
    private var lastBias: Float = 0
    private var wbLockedForSunset = false
    private var pendingZoomStop: LensStop?
    private var pendingZoomSince: TimeInterval = 0
    private var lastPOI: CGPoint?
    private var lastFPS: Double = 0
    private var autoISOForShutter: Float?

    func noteUserZoom(now: TimeInterval = CACurrentMediaTime()) { lastUserZoom = now }
    func reset() { pendingZoomStop = nil; lastBias = 0; wbLockedForSunset = false; autoISOForShutter = nil }

    func decide(_ input: Input) -> Decision {
        let a = input.analysis
        let now = a.timestamp
        var d = Decision()
        let effectiveScene = sceneFor(mode: input.mode, analysis: a)

        d.status = statusText(a, scene: effectiveScene)
        if input.mode == .autoAI, a.sceneType.recommendedMode != .autoAI, a.sceneConfidence > 0.6 {
            d.recommendedMode = a.sceneType.recommendedMode
        }

        // Focus/exposure follow the primary subject (faces/eyes first).
        if let p = a.primary, input.overrides.focusPosition == nil {
            var poi = CGPoint(x: p.rect.midX, y: p.rect.midY)
            if p.kind == .face, a.faces.count == 1 { poi.y = p.rect.minY + p.rect.height * 0.4 } // eyes
            if lastPOI.map({ hypot($0.x - poi.x, $0.y - poi.y) > 0.03 }) ?? true {
                d.pointOfInterest = poi
                lastPOI = poi
            }
        }

        // Exposure bias (only when user hasn't set one and auto EV is enabled).
        if input.overrides.exposureBias == nil, input.overrides.iso == nil, input.settings.autoExposureBias {
            let target = exposureBias(a, scene: effectiveScene, mode: input.mode)
            if abs(target - lastBias) >= 0.1 {
                // Move gradually: at most 0.15 EV per analysis tick.
                let step = max(-0.15, min(0.15, target - lastBias))
                lastBias += step
                d.exposureBias = lastBias
            }
        }

        // White balance: auto WB "corrects" sunsets to grey; daylight-lock keeps the warmth.
        if input.overrides.whiteBalanceKelvin == nil, input.capabilities.supportsCustomWhiteBalance, input.settings.style != .minimal {
            if effectiveScene == .sunset, !wbLockedForSunset {
                wbLockedForSunset = true
                d.whiteBalanceKelvin = .some(5600)
                d.notes.append("Daylight WB to keep sunset colors")
            } else if effectiveScene != .sunset, wbLockedForSunset {
                wbLockedForSunset = false
                d.whiteBalanceKelvin = .some(nil)
            }
        }

        // Shutter priority for action: keep ≤ 1/500s by trading ISO (real custom exposure).
        if (input.mode == .action || (input.mode == .autoAI && effectiveScene == .action)), input.overrides.iso == nil,
           input.capabilities.supportsCustomExposure {
            let minShutter = a.isLowLight ? 1.0 / 250 : 1.0 / 500
            d.shutterPriority = minShutter
        }

        // HDR: Smart HDR is applied by iOS with quality prioritization; we flag high-DR scenes.
        d.hdrActive = a.luma.highlightClip > 0.02 && a.luma.shadowClip > 0.04 || effectiveScene == .sunset || a.isBacklit

        // Video frame rate.
        if input.mode.isVideo, !input.isRecording {
            let fps: Double
            if a.frameMotion > 0.12 || effectiveScene == .action || effectiveScene == .pet {
                fps = min(60, input.capabilities.maxVideoFrameRate)
            } else if a.isLowLight {
                fps = 30
            } else {
                fps = 24
            }
            if fps != lastFPS { lastFPS = fps; d.videoFPS = fps }
        }

        // Smart zoom / lens choice.
        if input.overrides.zoom == nil, !input.isFront {
            d.zoom = zoomDecision(input, scene: effectiveScene, now: now)
        }
        return d
    }

    /// Shutter-priority controller: returns ISO to pair with `shutter` given current metering.
    func isoForShutter(_ shutter: Double, telemetry t: ExposureTelemetry, isoRange: ClosedRange<Float>) -> Float {
        // Current exposure ∝ iso * duration; exposureTargetOffset is in EV (negative = under).
        let currentISO = autoISOForShutter ?? t.iso
        let correction = pow(2, -t.exposureTargetOffset * 0.5)
        var iso = currentISO * Float(t.shutterSeconds / shutter)
        if autoISOForShutter != nil { iso = currentISO * correction }
        iso = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        autoISOForShutter = iso
        return iso
    }

    func clearShutterPriority() { autoISOForShutter = nil }

    // MARK: - Exposure

    private func exposureBias(_ a: SceneAnalysis, scene: SceneType, mode: ShootingMode) -> Float {
        var bias: Float = 0
        switch scene {
        case .sunset:
            bias = a.luma.highlightClip > 0.01 ? -0.7 : -0.3
        case .night:
            bias = -0.3 // keep night looking like night, protect light sources
        case .food:
            bias = 0.3
        case .landscape:
            if a.luma.topMean > 0.85 || a.luma.highlightClip > 0.03 { bias = -0.3 }
        case .document:
            bias = 0.3
        default:
            break
        }
        if a.isBacklit { bias = max(bias, 0.3) }
        if a.luma.highlightClip > 0.08, scene != .sunset { bias = min(bias, -0.3) }
        if a.luma.mean > 0.72, a.luma.highlightClip < 0.01, scene != .document { bias = max(bias, 0.3) } // snow/white scenes
        if mode == .pro { bias = 0 }
        return bias
    }

    // MARK: - Smart zoom

    private func zoomDecision(_ input: Input, scene: SceneType, now: TimeInterval) -> ZoomSuggestion? {
        let caps = input.capabilities
        let stops = caps.lenses
        guard stops.count > 1 else { return nil }
        let a = input.analysis
        let current = a.telemetry.displayZoom
        let currentStop = stops.min { abs($0.displayFactor - current) < abs($1.displayFactor - current) } ?? stops[0]

        var desired: CGFloat?
        var reason = ""

        func stopAtMost(_ z: CGFloat) -> LensStop? { stops.filter { $0.displayFactor <= z * 1.08 }.last }
        let tele = stops.last { $0.kind == .telephoto }
        let ultra = stops.first { $0.kind == .ultraWide }
        let wide = stops.first { $0.kind == .wide && $0.displayFactor == 1 } ?? stops.first { $0.displayFactor == 1 }

        switch scene {
        case .portrait:
            if let face = a.primary, face.kind == .face {
                // Head-and-shoulders: face ≈ 22% of frame height.
                let ideal = current * 0.22 / max(face.rect.height, 0.01)
                // Telephoto compresses features more flatteringly, but its smaller aperture
                // struggles in low light (iOS would crop the wide lens anyway).
                let lowLight = a.isLowLight
                if ideal >= 1.8, !lowLight { desired = ideal; reason = "Longer lens for a flattering portrait" }
                else if ideal < 0.8, ultra != nil, face.rect.height > 0.45 { desired = 1; reason = "Wider to fit your subject" }
                else if current < 1 { desired = 1; reason = "Main lens avoids wide-angle face distortion" }
            }
        case .group:
            if let u = a.primary?.rect {
                if u.minX < 0.04 || u.maxX > 0.96 { desired = currentStop.displayFactor * 0.6; reason = "Wider to fit everyone" }
                else if current > 1, u.width < 0.35 { desired = 1; reason = "Main lens for the sharpest group shot" }
            }
        case .pet, .action:
            if let s = a.primary {
                // Leave room for motion: subject ≈ 40% of frame height.
                let ideal = current * 0.4 / max(s.rect.height, 0.01)
                if s.rect.maxY > 0.97 || s.rect.minY < 0.03 || s.rect.minX < 0.03 || s.rect.maxX > 0.97 {
                    desired = currentStop.displayFactor * 0.6; reason = "Zoom out to keep the subject in frame"
                } else if ideal > 1.8, !a.isLowLight { desired = ideal; reason = "Closer framing on your subject" }
            }
        case .landscape, .sunset:
            if let vp = a.vanishingPoint, ultra != nil, current >= 1, scene == .landscape, vp.y > 0.2, vp.y < 0.8 {
                desired = ultra!.displayFactor; reason = "Ultra wide emphasises leading lines"
            } else if current < 1, scene == .sunset { desired = 1; reason = "Main lens keeps the sun large" }
        case .architecture:
            if let s = a.salientRegions.max(by: { $0.height < $1.height }), s.minY < 0.02, s.height > 0.7, ultra != nil, current >= 1 {
                desired = ultra!.displayFactor; reason = "Ultra wide to include the whole building"
            }
        case .food:
            if let two = stops.first(where: { abs($0.displayFactor - 2) < 0.1 }), current < 1.5, !a.isLowLight,
               (a.primary.map { $0.rect.width < 0.5 } ?? false) {
                desired = two.displayFactor; reason = "2× flattens perspective for food"
            }
        case .night:
            if current > 1.05, let wide { desired = wide.displayFactor; reason = "Main lens gathers the most light" }
        case .macro:
            // On macro-capable iPhones the virtual device switches to the ultra wide by itself;
            // we stay at 1× so that switch can happen. Elsewhere, back off to min focus.
            if current > 1.05, let wide { desired = wide.displayFactor; reason = "1× allows automatic macro focus" }
        default:
            break
        }

        guard var want = desired else { pendingZoomStop = nil; return nil }
        want = min(max(want, stops.first!.displayFactor), tele?.displayFactor ?? stops.last!.displayFactor)
        guard let target = stopAtMost(want) ?? stops.first, target != currentStop else { pendingZoomStop = nil; return nil }

        // Hysteresis: the same recommendation must persist ~1.2s.
        if pendingZoomStop != target { pendingZoomStop = target; pendingZoomSince = now; return nil }
        guard now - pendingZoomSince > 1.2 else { return nil }

        let userRecently = now - lastUserZoom < 6
        let cooled = now - lastZoomChange > 3
        let mayAuto = input.settings.autoLensSwitching && !userRecently && cooled && (!input.isRecording || input.directorActive)
        if mayAuto { lastZoomChange = now }
        return ZoomSuggestion(stop: target, reason: reason, auto: mayAuto)
    }

    private func sceneFor(mode: ShootingMode, analysis a: SceneAnalysis) -> SceneType {
        switch mode {
        case .autoAI, .pro, .cinematic: a.sceneType
        case .portrait: .portrait
        case .landscape: a.sceneType == .architecture || a.sceneType == .sunset ? a.sceneType : .landscape
        case .night: .night
        case .action: a.animals.isEmpty ? .action : .pet
        case .food: .food
        case .macro: .macro
        case .group: .group
        }
    }

    private func statusText(_ a: SceneAnalysis, scene: SceneType) -> String {
        if let p = a.primary {
            switch p.kind {
            case .face: return a.faces.count > 1 ? "Tracking \(a.faces.count) faces" : "Tracking face"
            case .animal(let n): return "Tracking \(n.lowercased())"
            case .person: return "Tracking person"
            case .salient: break
            }
        }
        switch scene {
        case .sunset: return "Sunset — protecting highlights"
        case .night: return "Low light — optimizing exposure"
        case .landscape: return "Landscape — balancing sky"
        case .architecture: return "Architecture — checking lines"
        case .food: return "Food detected"
        case .macro: return "Close-up focus"
        case .document: return "Document detected"
        default: return a.primary != nil ? "Subject locked" : "Analyzing scene"
        }
    }
}
