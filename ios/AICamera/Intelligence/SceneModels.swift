import CoreGraphics
import Foundation

/// All rects/points are normalized to the *displayed* (portrait, mirrored for selfie) frame,
/// origin top-left, so they map directly onto the preview.
struct DetectedSubject: Identifiable, Equatable {
    enum Kind: Equatable {
        case face
        case person
        case animal(String)
        case salient
    }

    var id = UUID()
    var kind: Kind
    var rect: CGRect
    var confidence: Float
    /// Face-only details.
    var eyesOpen: Bool?
    var lookingAtCamera: Bool?
    var roll: Double?
    var yaw: Double?
    var captureQuality: Float?

    var label: String {
        switch kind {
        case .face: "Face"
        case .person: "Person"
        case .animal(let name): name.capitalized
        case .salient: "Subject"
        }
    }

    var isAnimal: Bool { if case .animal = kind { true } else { false } }
}

enum SceneType: String, CaseIterable {
    case portrait, group, pet, landscape, architecture, food, sunset, night, macro, document, action, generic

    var title: String {
        switch self {
        case .portrait: "Portrait"
        case .group: "Group"
        case .pet: "Pet"
        case .landscape: "Landscape"
        case .architecture: "Architecture"
        case .food: "Food"
        case .sunset: "Sunset"
        case .night: "Low light"
        case .macro: "Close-up"
        case .document: "Document"
        case .action: "Motion"
        case .generic: "Scene"
        }
    }

    var symbol: String {
        switch self {
        case .portrait: "person.fill"
        case .group: "person.3.fill"
        case .pet: "pawprint.fill"
        case .landscape: "mountain.2.fill"
        case .architecture: "building.2.fill"
        case .food: "fork.knife"
        case .sunset: "sun.horizon.fill"
        case .night: "moon.fill"
        case .macro: "camera.macro"
        case .document: "doc.text.fill"
        case .action: "figure.run"
        case .generic: "viewfinder"
        }
    }

    var recommendedMode: ShootingMode {
        switch self {
        case .portrait: .portrait
        case .group: .group
        case .pet, .action: .action
        case .landscape, .architecture, .sunset: .landscape
        case .food: .food
        case .night: .night
        case .macro: .macro
        case .document, .generic: .autoAI
        }
    }
}

struct LumaStats: Equatable {
    var mean: Double = 0.5
    var shadowClip: Double = 0
    var highlightClip: Double = 0
    var topMean: Double = 0.5
    var bottomMean: Double = 0.5
    /// Average chroma of the upper half (YCbCr, 0..1, 0.5 neutral). High Cr / low Cb ⇒ warm sky.
    var topCb: Double = 0.5
    var topCr: Double = 0.5
    /// Estimated sky/ground boundary (0 top … 1 bottom) from row-luminance gradient.
    var horizonY: Double?
    var dynamicRange: Double { shadowClip + highlightClip }
}

struct SceneAnalysis {
    var timestamp: TimeInterval = 0
    var subjects: [DetectedSubject] = []
    var primary: DetectedSubject?
    var sceneType: SceneType = .generic
    var sceneConfidence: Double = 0
    var labels: [String] = []
    /// Degrees; positive = horizon rises to the right.
    var horizonAngle: Double?
    var luma = LumaStats()
    /// EXIF BrightnessValue (APEX). < -1 dim indoor, < -3 night, > 7 bright daylight.
    var brightnessValue: Double?
    var sharpness: Double = 0
    var frameMotion: Double = 0
    var symmetry: Double = 0
    var vanishingPoint: CGPoint?
    var clutter: Double = 0
    var salientRegions: [CGRect] = []
    var telemetry = ExposureTelemetry()
    var subjectLuma: Double?
    var bufferAspect: CGFloat = 3.0 / 4.0

    var faces: [DetectedSubject] { subjects.filter { $0.kind == .face } }
    var animals: [DetectedSubject] { subjects.filter(\.isAnimal) }
    var people: [DetectedSubject] { subjects.filter { $0.kind == .person } }

    var isLowLight: Bool { (brightnessValue ?? 5) < -1.0 || telemetry.iso > 1600 }
    var isVeryDark: Bool { (brightnessValue ?? 5) < -3.0 }
    var isBacklit: Bool {
        guard let s = subjectLuma else { return false }
        return luma.mean - s > 0.18 && luma.highlightClip > 0.02
    }
}

/// A single piece of composition / camera advice.
struct Guidance: Identifiable, Equatable {
    enum Kind: String { case move, zoom, tilt, level, distance, light, focus, mode, ready, info }
    enum Direction: Equatable { case left, right, up, down, forward, back, rotateLeft, rotateRight }

    let id: String
    var kind: Kind
    var text: String
    var priority: Int
    var direction: Direction?
    var actionTitle: String?

    static func == (a: Guidance, b: Guidance) -> Bool { a.id == b.id && a.text == b.text }
}

struct CompositionResult: Equatable {
    var score: Double = 0
    var guidance: [Guidance] = []
    /// Where the coach wants the primary subject to sit (normalized top-left).
    var targetPoint: CGPoint?
    var subjectCenter: CGPoint?
    var isReady: Bool { score >= 0.78 }
}
