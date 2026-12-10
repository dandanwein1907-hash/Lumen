import Foundation
import Observation

/// AI Director: walks the scene → subject → style → lens → exposure → position → moment
/// pipeline and (only if the user enabled auto-capture) fires the shutter after a visible
/// countdown once the shot is ready and steady.
@Observable
final class AIDirector {
    enum Phase: Equatable {
        case off
        case analyzing
        case optimizing
        case guiding
        case ready
        case countdown
        case cooldown
    }

    enum Step: Int, CaseIterable {
        case scene, subject, style, lens, exposure, position, moment
        var title: String {
            switch self {
            case .scene: "Scene"
            case .subject: "Subject"
            case .style: "Style"
            case .lens: "Lens"
            case .exposure: "Exposure"
            case .position: "Framing"
            case .moment: "Moment"
            }
        }
    }

    var isActive = false {
        didSet { if !isActive { phase = .off; completed = []; countdownProgress = 0 } else { phase = .analyzing; startedAt = now() } }
    }
    private(set) var phase: Phase = .off
    private(set) var completed: Set<Step> = []
    private(set) var countdownProgress: Double = 0
    private(set) var headline = ""

    @ObservationIgnored private var startedAt: TimeInterval = 0
    @ObservationIgnored private var readySince: TimeInterval?
    @ObservationIgnored private var lastCapture: TimeInterval = 0
    @ObservationIgnored private var lastCaptureSubject: CGPoint?
    @ObservationIgnored private var lastZoomActivity: TimeInterval = 0

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func noteZoomActivity() { lastZoomActivity = now() }

    /// Returns true exactly when an automatic capture should fire.
    func update(analysis a: SceneAnalysis, composition: CompositionResult, steady: Bool,
                autoCapture: Bool, delay: Double, captureBusy: Bool) -> Bool {
        guard isActive else { return false }
        let t = now()
        var done: Set<Step> = []

        if t - startedAt > 0.4, a.sceneConfidence > 0.3 { done.insert(.scene) }
        if a.primary != nil || [.landscape, .sunset, .architecture, .night].contains(a.sceneType) { done.insert(.subject) }
        if done.contains(.scene) { done.insert(.style) }
        let lensSettled = t - lastZoomActivity > 1.0
        if lensSettled && done.contains(.subject) { done.insert(.lens) }
        let exposureSettled = abs(a.telemetry.exposureTargetOffset) < 0.35
        if exposureSettled { done.insert(.exposure) }
        if composition.score > 0.72 { done.insert(.position) }
        let faces = a.faces
        let goodMoment = faces.allSatisfy { $0.eyesOpen != false } && (faces.count < 2 || faces.allSatisfy { $0.lookingAtCamera != false })
        if done.contains(.position) && goodMoment && steady { done.insert(.moment) }
        completed = done

        if phase == .cooldown {
            let moved = zip([composition.subjectCenter], [lastCaptureSubject]).contains { cur, last in
                guard let cur, let last else { return true }
                return hypot(cur.x - last.x, cur.y - last.y) > 0.12
            }
            if t - lastCapture > 4 || (t - lastCapture > 1.5 && moved) { phase = .guiding } else { return false }
        }

        if !done.contains(.scene) || !done.contains(.subject) { phase = .analyzing; headline = "Reading the scene"; readySince = nil; countdownProgress = 0; return false }
        if !lensSettled || !exposureSettled { phase = .optimizing; headline = "Optimizing lens & exposure"; readySince = nil; countdownProgress = 0; return false }
        if !done.contains(.moment) {
            phase = .guiding
            headline = composition.guidance.first?.text ?? "Adjusting framing"
            readySince = nil
            countdownProgress = 0
            return false
        }

        if readySince == nil { readySince = t }
        guard autoCapture else { phase = .ready; headline = "Ready — tap the shutter"; return false }
        guard !captureBusy else { return false }
        phase = .countdown
        headline = "Hold still…"
        countdownProgress = min(1, (t - (readySince ?? t)) / max(0.3, delay))
        if countdownProgress >= 1 {
            lastCapture = t
            lastCaptureSubject = composition.subjectCenter
            readySince = nil
            countdownProgress = 0
            phase = .cooldown
            headline = "Captured"
            return true
        }
        return false
    }
}
