import CoreGraphics
import Foundation

/// Turns live scene analysis + device attitude into concrete, frame-specific framing advice and
/// a 0…1 composition score. Pure logic, no UI; debouncing lives in `GuidanceDebouncer`.
struct CompositionCoach {

    struct Context {
        var analysis: SceneAnalysis
        var mode: ShootingMode
        var levelAngle: Double
        var pitch: Double
        var orientation: MotionMonitor.Orientation
        var shake: Double
        var isFront: Bool
        var canZoomIn: Bool
        var canZoomOut: Bool
    }

    func evaluate(_ c: Context) -> CompositionResult {
        let a = c.analysis
        var g: [Guidance] = []
        var parts: [(score: Double, weight: Double)] = []
        var result = CompositionResult()
        let hFlip: (Guidance.Direction) -> Guidance.Direction = { d in
            guard c.isFront else { return d }
            switch d {
            case .left: return .right
            case .right: return .left
            default: return d
            }
        }
        func dirWord(_ d: Guidance.Direction) -> String {
            switch d {
            case .left: "left"
            case .right: "right"
            default: ""
            }
        }

        // 1. Level / horizon.
        let scene = a.sceneType
        let horizonMatters = [.landscape, .sunset, .architecture].contains(scene) || c.mode == .landscape
        if c.orientation != .faceUp, c.orientation != .faceDown {
            let tilt = (horizonMatters ? a.horizonAngle : nil) ?? c.levelAngle
            let tol = horizonMatters ? 1.0 : 2.5
            if abs(tilt) > tol, abs(tilt) < 30 {
                let rotateDir: Guidance.Direction = tilt > 0 ? .rotateLeft : .rotateRight
                g.append(.init(id: "level", kind: .level,
                               text: horizonMatters ? "Straighten the horizon" : "Level the camera",
                               priority: horizonMatters ? 85 : 50, direction: rotateDir))
            }
            parts.append((max(0, 1 - abs(tilt) / 8), horizonMatters ? 1.5 : 0.6))
        }

        // 2. Subject placement.
        if let p = a.primary {
            let r = p.rect
            let center = CGPoint(x: r.midX, y: r.midY)
            result.subjectCenter = center
            var target = center
            let isFaceLike = p.kind == .face
            let eyeY = isFaceLike ? r.minY + r.height * 0.4 : center.y

            switch scene {
            case .portrait, .pet:
                let off = center.x - 0.5
                target.x = abs(off) < 0.09 ? 0.5 : (off < 0 ? 1.0 / 3 : 2.0 / 3)
                target.y = isFaceLike ? center.y + (1.0 / 3 - eyeY) : min(center.y, 0.5)
            case .group:
                target = CGPoint(x: 0.5, y: isFaceLike ? r.midY + (0.38 - r.midY) : 0.45)
            case .food, .macro, .document:
                target = CGPoint(x: 0.5, y: 0.5)
            default:
                let area = r.width * r.height
                if area < 0.25 {
                    target.x = center.x < 0.5 ? 1.0 / 3 : 2.0 / 3
                    target.y = center.y < 0.5 ? 1.0 / 3 : 2.0 / 3
                    if a.symmetry > 0.82, abs(center.x - 0.5) < 0.12 { target.x = 0.5 }
                }
            }
            result.targetPoint = target
            let dx = center.x - target.x
            let dy = (isFaceLike ? eyeY : center.y) - (isFaceLike ? 1.0 / 3 : target.y)
            let dist = hypot(dx, isFaceLike && scene == .portrait ? dy : center.y - target.y)
            parts.append((max(0, 1 - Double(dist) / 0.3), 2))

            // Edges / cropping.
            let edgeMargin: CGFloat = 0.025
            let touchesLeft = r.minX < edgeMargin, touchesRight = r.maxX > 1 - edgeMargin
            let touchesTop = r.minY < edgeMargin, touchesBottom = r.maxY > 1 - edgeMargin
            let touching = [touchesLeft, touchesRight, touchesTop, touchesBottom].filter { $0 }.count
            if touching >= 2 || (touchesLeft && touchesRight) {
                if c.canZoomOut {
                    g.append(.init(id: "zoomout", kind: .zoom, text: "Zoom out to include the entire subject", priority: 90,
                                   direction: .back, actionTitle: "Zoom out"))
                } else {
                    g.append(.init(id: "stepback", kind: .distance, text: "Step back a little", priority: 90, direction: .back))
                }
                parts.append((0.2, 2))
            } else if touchesLeft || touchesRight {
                let d = hFlip(touchesLeft ? .left : .right)
                g.append(.init(id: "edge", kind: .move, text: "Your subject is too close to the edge — move \(dirWord(d))",
                               priority: 80, direction: d))
                parts.append((0.4, 1.5))
            } else if touchesTop, isFaceLike {
                g.append(.init(id: "headroom-cut", kind: .tilt, text: "Raise the camera slightly — don't crop the head", priority: 82, direction: .up))
                parts.append((0.3, 1.5))
            } else {
                parts.append((1, 1.5))
            }

            // Subject size.
            if scene == .portrait, isFaceLike {
                if r.height < 0.07 {
                    g.append(.init(id: "closer", kind: c.canZoomIn ? .zoom : .distance,
                                   text: c.canZoomIn ? "Zoom in — your subject is small" : "Step closer to your subject",
                                   priority: 60, direction: .forward, actionTitle: c.canZoomIn ? "Zoom in" : nil))
                    parts.append((0.5, 1))
                } else if r.height > 0.55 {
                    g.append(.init(id: "tooclose", kind: .distance, text: "Step back a little", priority: 65, direction: .back))
                    parts.append((0.5, 1))
                }
            }

            // Fine positioning (only once bigger issues are resolved).
            if touching == 0 {
                if abs(dx) > 0.08 {
                    let d = hFlip(dx > 0 ? .right : .left)
                    g.append(.init(id: "pan", kind: .move, text: "Move slightly to your \(dirWord(d))", priority: 40, direction: d))
                }
                let vy = isFaceLike && (scene == .portrait || scene == .group) ? dy : center.y - target.y
                if abs(vy) > 0.09 {
                    g.append(vy < 0
                             ? .init(id: "raise", kind: .tilt, text: isFaceLike ? "Raise the camera slightly — too much headroom" : "Raise the camera slightly", priority: 38, direction: .up)
                             : .init(id: "lower", kind: .tilt, text: "Lower the camera slightly", priority: 38, direction: .down))
                }
            }

            // Group: eyes and gaze.
            let faces = a.faces
            if faces.count >= 2 {
                let closed = faces.filter { $0.eyesOpen == false }.count
                let away = faces.filter { $0.lookingAtCamera == false }.count
                if closed > 0 {
                    g.append(.init(id: "eyes", kind: .info, text: closed == 1 ? "Someone's eyes are closed" : "\(closed) people have closed eyes", priority: 70))
                } else if away > 0 {
                    g.append(.init(id: "gaze", kind: .info, text: "Not everyone is looking at the camera", priority: 55))
                }
                parts.append((closed == 0 && away == 0 ? 1 : 0.4, 1.5))
            } else if let f = faces.first, f.eyesOpen == false {
                g.append(.init(id: "blink", kind: .info, text: "Eyes closed — wait for it", priority: 60))
                parts.append((0.3, 1))
            }

            // Pets at eye level.
            if scene == .pet, c.pitch < -25 {
                g.append(.init(id: "eyelevel", kind: .tilt, text: "Get down to your pet's eye level", priority: 45, direction: .down))
            }

            // Background.
            if (scene == .portrait || scene == .pet) && a.clutter > 0.6 {
                g.append(.init(id: "clutter", kind: .info, text: "Busy background — try a plainer backdrop or Portrait blur", priority: 30))
                parts.append((0.6, 0.6))
            }
            if a.isBacklit {
                g.append(.init(id: "backlit", kind: .light, text: "Subject is backlit — turn them toward the light or use fill flash",
                               priority: 58, actionTitle: "Fill flash"))
            }
        } else {
            // No subject: landscapes, scenes.
            if let hy = a.luma.horizonY, horizonMatters {
                let wantsSky = scene == .sunset || a.luma.topCr > 0.54
                let target = wantsSky ? 2.0 / 3 : 1.0 / 3
                result.targetPoint = CGPoint(x: 0.5, y: target)
                if abs(hy - target) > 0.1, abs(hy - 0.5) < 0.12 {
                    g.append(.init(id: "horizon-third", kind: .tilt,
                                   text: wantsSky ? "Tilt up — give the sky two-thirds of the frame" : "Tilt down — put the horizon on the upper third",
                                   priority: 42, direction: wantsSky ? .up : .down))
                }
                parts.append((max(0, 1 - abs(hy - target) / 0.25), 1.2))
            }
        }

        // 3. Perspective.
        if scene == .architecture, abs(c.pitch) > 7, c.orientation != .faceUp {
            g.append(.init(id: "verticals", kind: .tilt, text: "Hold the phone upright to keep vertical lines straight", priority: 48,
                           direction: c.pitch > 0 ? .down : .up))
            parts.append((max(0, 1 - abs(c.pitch) / 20), 1))
        }
        if scene == .food, c.orientation != .faceUp, abs(c.pitch) < 15 {
            g.append(.init(id: "food-angle", kind: .tilt, text: "Shoot from 45° or straight overhead", priority: 35))
        }
        if let vp = a.vanishingPoint, a.primary == nil, horizonMatters || scene == .architecture || scene == .generic {
            parts.append((max(0, 1 - Double(min(abs(vp.x - 0.5), abs(vp.x - 1.0 / 3), abs(vp.x - 2.0 / 3))) / 0.2), 0.6))
        }

        // 4. Stability / sharpness.
        let needsSteady = a.isLowLight || c.mode == .night
        if c.shake > (needsSteady ? 0.12 : 0.35) {
            g.append(.init(id: "steady", kind: .focus, text: needsSteady ? "Low light — hold very still" : "Hold steady", priority: needsSteady ? 75 : 45))
        }
        parts.append((max(0, 1 - c.shake / (needsSteady ? 0.25 : 0.6)), needsSteady ? 1.5 : 0.8))
        parts.append((min(1, a.sharpness * 2.5), 0.8))

        let total = parts.reduce(0) { $0 + $1.weight }
        result.score = total > 0 ? parts.reduce(0) { $0 + $1.score * $1.weight } / total : 0
        if g.filter({ $0.priority >= 40 }).isEmpty, result.score > 0.78 {
            g.append(.init(id: "ready", kind: .ready, text: "Perfect composition. Ready to capture.", priority: 10))
        }
        result.guidance = g.sorted { $0.priority > $1.priority }
        return result
    }
}

/// Prevents advice from flickering: a hint must persist before it shows, and stays briefly.
final class GuidanceDebouncer {
    private var candidate: Guidance?
    private var candidateSince: TimeInterval = 0
    private(set) var current: Guidance?
    private var shownAt: TimeInterval = 0

    func update(_ top: Guidance?, now: TimeInterval) -> Guidance? {
        if top?.id != candidate?.id {
            candidate = top
            candidateSince = now
        } else if let top { candidate = top }
        let settle = (top?.priority ?? 0) >= 80 ? 0.35 : 0.8
        if candidate?.id != current?.id, now - candidateSince > settle, now - shownAt > 1.2 || current == nil {
            current = candidate
            shownAt = now
        } else if candidate?.id == current?.id {
            current = candidate
        }
        return current
    }
}
