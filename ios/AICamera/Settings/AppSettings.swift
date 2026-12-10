import Foundation
import Observation

/// User's preferred look. Drives both live capture hints and post-capture enhancement.
enum PhotoStyle: String, CaseIterable, Identifiable, Codable {
    case natural, cinematic, vibrant, professional, minimal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .natural: "Natural"
        case .cinematic: "Cinematic"
        case .vibrant: "Vibrant"
        case .professional: "Professional"
        case .minimal: "Minimal processing"
        }
    }

    var subtitle: String {
        switch self {
        case .natural: "True-to-life color, gentle tone mapping"
        case .cinematic: "Soft contrast, warm highlights, teal shadows"
        case .vibrant: "Richer color without clipping skin tones"
        case .professional: "Neutral, crisp, accurate white balance"
        case .minimal: "Only noise and exposure fixes"
        }
    }
}

enum GuidanceLevel: String, CaseIterable, Identifiable, Codable {
    case off, subtle, detailed
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// Persisted user preferences (UserDefaults, local only).
@Observable
final class AppSettings {
    static let shared = AppSettings()

    @ObservationIgnored private let store = UserDefaults.standard

    var style: PhotoStyle { didSet { save(style.rawValue, "style") } }
    var guidance: GuidanceLevel { didSet { save(guidance.rawValue, "guidance") } }
    var showGrid: Bool { didSet { save(showGrid, "showGrid") } }
    var showLevel: Bool { didSet { save(showLevel, "showLevel") } }
    var showSubjectBoxes: Bool { didSet { save(showSubjectBoxes, "showSubjectBoxes") } }
    var autoLensSwitching: Bool { didSet { save(autoLensSwitching, "autoLensSwitching") } }
    var autoExposureBias: Bool { didSet { save(autoExposureBias, "autoExposureBias") } }
    var autoModeSwitching: Bool { didSet { save(autoModeSwitching, "autoModeSwitching") } }
    /// AI Director auto-shutter. Off by default: never capture without explicit opt-in.
    var directorAutoCapture: Bool { didSet { save(directorAutoCapture, "directorAutoCapture") } }
    var directorDelay: Double { didSet { save(directorDelay, "directorDelay") } }
    var bestShotBurst: Bool { didSet { save(bestShotBurst, "bestShotBurst") } }
    var autoEnhanceOnCapture: Bool { didSet { save(autoEnhanceOnCapture, "autoEnhanceOnCapture") } }
    var saveToPhotos: Bool { didSet { save(saveToPhotos, "saveToPhotos") } }
    var haptics: Bool { didSet { save(haptics, "haptics") } }
    var preferHEIF: Bool { didSet { save(preferHEIF, "preferHEIF") } }
    var captureRAW: Bool { didSet { save(captureRAW, "captureRAW") } }

    private init() {
        let defaults = UserDefaults.standard
        func b(_ k: String, _ d: Bool) -> Bool { defaults.object(forKey: k) as? Bool ?? d }
        style = PhotoStyle(rawValue: defaults.string(forKey: "style") ?? "") ?? .natural
        guidance = GuidanceLevel(rawValue: defaults.string(forKey: "guidance") ?? "") ?? .subtle
        showGrid = b("showGrid", true)
        showLevel = b("showLevel", true)
        showSubjectBoxes = b("showSubjectBoxes", true)
        autoLensSwitching = b("autoLensSwitching", true)
        autoExposureBias = b("autoExposureBias", true)
        autoModeSwitching = b("autoModeSwitching", false)
        directorAutoCapture = b("directorAutoCapture", false)
        directorDelay = defaults.object(forKey: "directorDelay") as? Double ?? 1.5
        bestShotBurst = b("bestShotBurst", true)
        autoEnhanceOnCapture = b("autoEnhanceOnCapture", false)
        saveToPhotos = b("saveToPhotos", true)
        haptics = b("haptics", true)
        preferHEIF = b("preferHEIF", true)
        captureRAW = b("captureRAW", false)
    }

    private func save(_ value: Any, _ key: String) { store.set(value, forKey: key) }
}
