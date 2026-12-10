import CoreMotion
import Foundation
import Observation

/// Device attitude for the level, the "hold steady" logic and orientation-aware guidance.
@Observable
final class MotionMonitor {
    enum Orientation { case portrait, portraitUpsideDown, landscapeLeft, landscapeRight, faceUp, faceDown }

    /// Degrees the phone is rolled away from level in its current orientation.
    private(set) var levelAngle: Double = 0
    /// Degrees the camera points above (+) / below (−) the horizon.
    private(set) var pitch: Double = 0
    private(set) var orientation: Orientation = .portrait
    /// Smoothed angular velocity (rad/s). < 0.05 is tripod-steady, > 0.5 is waving around.
    private(set) var shake: Double = 0
    var isSteady: Bool { shake < 0.12 }
    var isLevel: Bool { abs(levelAngle) < 1.0 }

    private let manager = CMMotionManager()
    private let queue = OperationQueue()

    init() { queue.maxConcurrentOperationCount = 1 }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            let g = m.gravity
            let r = m.rotationRate
            let rate = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()

            let orientation: Orientation
            if abs(g.z) > 0.85 { orientation = g.z < 0 ? .faceUp : .faceDown }
            else if abs(g.x) > abs(g.y) { orientation = g.x < 0 ? .landscapeLeft : .landscapeRight }
            else { orientation = g.y < 0 ? .portrait : .portraitUpsideDown }

            let level: Double
            switch orientation {
            case .landscapeLeft, .landscapeRight:
                level = atan2(g.y, abs(g.x)) * 180 / .pi * (g.x < 0 ? -1 : 1)
            case .portraitUpsideDown:
                level = atan2(-g.x, g.y) * 180 / .pi
            default:
                level = atan2(g.x, -g.y) * 180 / .pi
            }
            let pitch = atan2(-g.z, (g.x * g.x + g.y * g.y).squareRoot()) * -180 / .pi

            DispatchQueue.main.async {
                self.orientation = orientation
                self.levelAngle = self.levelAngle * 0.6 + level * 0.4
                self.pitch = self.pitch * 0.7 + pitch * 0.3
                self.shake = self.shake * 0.8 + rate * 0.2
            }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}
