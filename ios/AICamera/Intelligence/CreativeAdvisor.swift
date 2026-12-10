import CoreLocation
import Foundation
import Observation

/// Golden-hour assistant + creative scene ideas. Location is optional and only requested when
/// the user enables precise golden-hour timing; without it we fall back to measured light color.
@Observable
final class CreativeAdvisor: NSObject, CLLocationManagerDelegate {

    struct Idea: Identifiable, Equatable {
        let id: String
        let text: String
        let symbol: String
        /// Optional one-tap action the UI can run (e.g. silhouette exposure).
        var action: Action?
        enum Action: Equatable { case exposure(Float), mode(ShootingMode), zoom(CGFloat), portraitBlur }
    }

    enum LightPhase: Equatable {
        case goldenHour(minutesLeft: Int?)
        case blueHour
        case harshMidday
        case daylight
        case night
        case unknown

        var title: String? {
            switch self {
            case .goldenHour(let m): m.map { "Golden hour · \($0) min left" } ?? "Golden light"
            case .blueHour: "Blue hour"
            case .harshMidday: "Harsh midday light"
            default: nil
            }
        }
    }

    private(set) var lightPhase: LightPhase = .unknown
    private(set) var idea: Idea?
    private(set) var locationAuthorized = false

    @ObservationIgnored private let locationManager = CLLocationManager()
    @ObservationIgnored private var location: CLLocation?
    @ObservationIgnored private var dismissed: Set<String> = []
    @ObservationIgnored private var lastIdeaChange: TimeInterval = 0

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        let s = locationManager.authorizationStatus
        locationAuthorized = s == .authorizedWhenInUse || s == .authorizedAlways
        if locationAuthorized { locationManager.requestLocation() }
    }

    func enablePreciseGoldenHour() {
        locationManager.requestWhenInUseAuthorization()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        locationAuthorized = s == .authorizedWhenInUse || s == .authorizedAlways
        if locationAuthorized { manager.requestLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) { location = locations.last }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    func dismissCurrentIdea() {
        if let idea { dismissed.insert(idea.id) }
        idea = nil
    }

    // MARK: Update (main thread, throttled by caller)

    func update(analysis a: SceneAnalysis, mode: ShootingMode, now: TimeInterval = Date().timeIntervalSince1970) {
        lightPhase = computePhase(a)
        guard now - lastIdeaChange > 8 || idea == nil else { return }
        let next = makeIdea(a, mode: mode)
        if next?.id != idea?.id {
            idea = next
            lastIdeaChange = now
        }
    }

    private func computePhase(_ a: SceneAnalysis) -> LightPhase {
        if let location {
            let elev = SolarPosition.elevation(date: Date(), coordinate: location.coordinate)
            if elev < -6 { return .night }
            if elev < -0.8 { return .blueHour }
            if elev < 8 {
                // Minutes until the sun crosses -0.8° (or 8° in the morning).
                let mins = SolarPosition.minutesUntilElevationLeaves(range: -0.8...8, from: Date(), coordinate: location.coordinate)
                return .goldenHour(minutesLeft: mins)
            }
            if elev > 55 { return .harshMidday }
            return .daylight
        }
        // Heuristic from what the sensor sees: warm, moderately bright outdoor light.
        guard let bv = a.brightnessValue else { return .unknown }
        let kelvin = a.telemetry.colorTemperature
        if bv < -3 { return .night }
        if bv > 3, bv < 8, kelvin < 4300, a.luma.topCr > 0.53 { return .goldenHour(minutesLeft: nil) }
        if bv > 9.5, kelvin > 5200 { return .harshMidday }
        return .daylight
    }

    private func makeIdea(_ a: SceneAnalysis, mode: ShootingMode) -> Idea? {
        var c: [Idea] = []
        let hasPerson = !a.faces.isEmpty || !a.people.isEmpty
        if case .goldenHour = lightPhase {
            c.append(hasPerson
                     ? Idea(id: "gh-portrait", text: "Golden hour: place the sun behind or beside your subject for a warm rim light", symbol: "sun.haze.fill")
                     : Idea(id: "gh-scene", text: "Golden hour: low side light brings out texture — shoot across the light", symbol: "sun.haze.fill"))
        }
        if lightPhase == .harshMidday, hasPerson {
            c.append(Idea(id: "harsh", text: "Harsh overhead sun — move your subject into open shade for even skin tones", symbol: "sun.max.trianglebadge.exclamationmark"))
        }
        if lightPhase == .blueHour {
            c.append(Idea(id: "blue", text: "Blue hour: city lights + deep blue sky. Hold steady or brace the phone", symbol: "moon.haze.fill"))
        }
        switch a.sceneType {
        case .sunset where hasPerson:
            c.append(Idea(id: "silhouette", text: "Try a silhouette: expose for the sky", symbol: "person.fill.viewfinder", action: .exposure(-1.7)))
        case .sunset:
            c.append(Idea(id: "sunset-fg", text: "Include a foreground object to give the sunset scale", symbol: "sun.horizon"))
        case .landscape:
            if a.vanishingPoint != nil {
                c.append(Idea(id: "lines", text: "Leading lines found — let them draw the eye toward the horizon", symbol: "line.diagonal"))
            }
            if a.labels.contains(where: { $0.contains("lake") || $0.contains("water") || $0.contains("river") }) {
                c.append(Idea(id: "reflection", text: "Lower the camera close to the water for a reflection", symbol: "water.waves"))
            }
            c.append(Idea(id: "pano-depth", text: "Add depth: frame with something close in the foreground", symbol: "square.stack.3d.down.forward"))
        case .architecture:
            if a.symmetry > 0.75 { c.append(Idea(id: "sym", text: "Strong symmetry — center the building for a bold frame", symbol: "rectangle.split.2x1")) }
            c.append(Idea(id: "lookup", text: "Try a dramatic upward angle with the ultra wide", symbol: "arrow.up.forward", action: .zoom(0.5)))
        case .portrait:
            if a.clutter > 0.5 { c.append(Idea(id: "blur", text: "Busy background — enable Portrait blur after capture", symbol: "camera.aperture", action: .portraitBlur)) }
            c.append(Idea(id: "portrait-angle", text: "Hold the camera slightly above eye level for a flattering angle", symbol: "arrow.up.and.person.rectangle.portrait"))
        case .pet:
            c.append(Idea(id: "pet-level", text: "Get down to eye level and make a sound to catch their attention", symbol: "pawprint"))
        case .food:
            c.append(Idea(id: "food-overhead", text: "Flat dishes look best overhead; tall ones at 45°", symbol: "fork.knife", action: .mode(.food)))
        case .night:
            c.append(Idea(id: "night-brace", text: "Lean on a wall or table — steadier means cleaner low-light shots", symbol: "hand.raised"))
        case .group:
            c.append(Idea(id: "group-best", text: "Best Shot is on: we'll take a burst and pick the one with everyone's eyes open", symbol: "person.3.sequence"))
        case .macro:
            c.append(Idea(id: "macro-light", text: "Side light reveals texture in close-ups", symbol: "light.max"))
        default:
            break
        }
        return c.first { !dismissed.contains($0.id) }
    }
}

/// NOAA-style solar elevation (accurate to ~0.5°, plenty for golden-hour timing).
enum SolarPosition {
    static func elevation(date: Date, coordinate: CLLocationCoordinate2D) -> Double {
        let jd = date.timeIntervalSince1970 / 86400 + 2440587.5
        let n = jd - 2451545.0
        let L = (280.460 + 0.9856474 * n).truncatingRemainder(dividingBy: 360)
        let g = (357.528 + 0.9856003 * n).truncatingRemainder(dividingBy: 360) * .pi / 180
        let lambda = (L + 1.915 * sin(g) + 0.020 * sin(2 * g)) * .pi / 180
        let epsilon = (23.439 - 0.0000004 * n) * .pi / 180
        let decl = asin(sin(epsilon) * sin(lambda))
        let ra = atan2(cos(epsilon) * sin(lambda), cos(lambda))
        let gmst = (18.697374558 + 24.06570982441908 * n).truncatingRemainder(dividingBy: 24)
        let lst = (gmst * 15 + coordinate.longitude) * .pi / 180
        let ha = lst - ra
        let lat = coordinate.latitude * .pi / 180
        let el = asin(sin(lat) * sin(decl) + cos(lat) * cos(decl) * cos(ha))
        return el * 180 / .pi
    }

    static func minutesUntilElevationLeaves(range: ClosedRange<Double>, from date: Date, coordinate: CLLocationCoordinate2D) -> Int? {
        for m in stride(from: 2, through: 180, by: 2) {
            let e = elevation(date: date.addingTimeInterval(Double(m) * 60), coordinate: coordinate)
            if !range.contains(e) { return m }
        }
        return nil
    }
}
