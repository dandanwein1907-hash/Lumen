import AVFoundation
import CoreGraphics
import Foundation

/// Shooting modes. `autoAI` lets the scene engine pick a profile per frame.
enum ShootingMode: String, CaseIterable, Identifiable, Codable {
    case autoAI, portrait, landscape, night, action, food, macro, group, cinematic, pro

    var id: String { rawValue }

    var title: String {
        switch self {
        case .autoAI: "AUTO AI"
        case .portrait: "PORTRAIT"
        case .landscape: "LANDSCAPE"
        case .night: "NIGHT"
        case .action: "ACTION"
        case .food: "FOOD"
        case .macro: "MACRO"
        case .group: "GROUP"
        case .cinematic: "CINEMATIC"
        case .pro: "PRO"
        }
    }

    var symbol: String {
        switch self {
        case .autoAI: "sparkles"
        case .portrait: "person.crop.circle"
        case .landscape: "mountain.2"
        case .night: "moon.stars"
        case .action: "figure.run"
        case .food: "fork.knife"
        case .macro: "camera.macro"
        case .group: "person.3"
        case .cinematic: "film"
        case .pro: "slider.horizontal.3"
        }
    }

    var isVideo: Bool { self == .cinematic }
}

enum FlashSetting: String, CaseIterable {
    case auto, on, off
    var symbol: String {
        switch self {
        case .auto: "bolt.badge.automatic"
        case .on: "bolt.fill"
        case .off: "bolt.slash"
        }
    }
    var avMode: AVCaptureDevice.FlashMode {
        switch self {
        case .auto: .auto
        case .on: .on
        case .off: .off
        }
    }
}

enum CameraPosition { case back, front }

/// A physical lens exposed to the user as a zoom stop ("0.5×", "1×", "3×").
/// `factor` is in the virtual device's zoom space; `displayFactor` is what users see (wide = 1×).
struct LensStop: Identifiable, Hashable {
    enum Kind: String { case ultraWide, wide, telephoto }
    let kind: Kind
    let factor: CGFloat
    let displayFactor: CGFloat
    /// 35mm-equivalent focal length when we can derive it.
    let equivalentFocalLength: Int?
    var id: String { "\(kind.rawValue)-\(factor)" }

    var label: String {
        let v = displayFactor
        if v < 1 { return String(format: ".%d", Int((v * 10).rounded())) }
        if v == v.rounded() { return "\(Int(v))" }
        return String(format: "%.1f", v)
    }
}

/// What the hardware actually exposes. Shown in Settings → Camera Hardware so we never pretend.
struct HardwareCapabilities {
    var deviceName = "—"
    var lenses: [LensStop] = []
    var hasVirtualDevice = false
    var minZoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var maxOpticalDisplayZoom: CGFloat = 1
    var supportsCustomExposure = false
    var isoRange: ClosedRange<Float> = 0...0
    var exposureDurationRange: ClosedRange<Double> = 0...0
    var supportsCustomWhiteBalance = false
    var supportsManualFocus = false
    var supportsFlash = false
    var supportsTorch = false
    var supportsDepthDelivery = false
    var supportsPortraitEffectsMatte = false
    var supportsMacroAutoSwitch = false
    var minimumFocusDistanceMM: Int = 0
    var maxPhotoDimensions: CMVideoDimensions?
    var maxVideoFrameRate: Double = 30
    var supportsCinematicStabilization = false
    var supportsHDRVideo = false
    var supportsRAW = false
}

/// Exposure / colour readings from the live device, used by the AI engine and HUD.
struct ExposureTelemetry: Equatable {
    var iso: Float = 0
    var shutterSeconds: Double = 0
    var exposureTargetOffset: Float = 0
    var exposureBias: Float = 0
    var lensPosition: Float = 0
    var colorTemperature: Float = 5500
    var tint: Float = 0
    var zoom: CGFloat = 1
    var displayZoom: CGFloat = 1
    var activeLens: LensStop.Kind = .wide

    var shutterLabel: String {
        guard shutterSeconds > 0 else { return "—" }
        if shutterSeconds >= 1 { return String(format: "%.1fs", shutterSeconds) }
        return "1/\(Int((1 / shutterSeconds).rounded()))"
    }
}

/// Manual overrides. `nil` means "AI / auto controls it".
struct ManualOverrides: Equatable {
    var exposureBias: Float?
    var iso: Float?
    var shutterSeconds: Double?
    var whiteBalanceKelvin: Float?
    var focusPosition: Float?
    var zoom: CGFloat?

    var isEmpty: Bool { self == ManualOverrides() }
}

enum CameraError: LocalizedError {
    case unauthorized
    case noCamera
    case configurationFailed(String)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "Camera access is off. Enable it in Settings to start shooting."
        case .noCamera: "No camera is available on this device."
        case .configurationFailed(let s): "Camera setup failed: \(s)"
        case .captureFailed(let s): "Capture failed: \(s)"
        }
    }
}
