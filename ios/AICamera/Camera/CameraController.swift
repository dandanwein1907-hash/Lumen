import AVFoundation
import Observation
import UIKit

/// Main-actor orchestrator: camera hardware ↔ AI analysis ↔ decisions ↔ UI state.
@MainActor
@Observable
final class CameraController {

    // MARK: Published UI state

    enum SessionState: Equatable { case idle, needsPermission, denied, running, failed(String) }

    var state: SessionState = .idle
    private(set) var capabilities = HardwareCapabilities()
    private(set) var position: CameraPosition = .back
    private(set) var mode: ShootingMode = .autoAI
    var flash: FlashSetting = .auto
    private(set) var overrides = ManualOverrides()
    private(set) var telemetry = ExposureTelemetry()
    private(set) var analysis = SceneAnalysis()
    private(set) var composition = CompositionResult()
    private(set) var guidance: Guidance?
    private(set) var zoomSuggestion: AutoCameraEngine.ZoomSuggestion?
    private(set) var modeSuggestion: ShootingMode?
    private(set) var aiStatus = "Starting camera"
    private(set) var hdrActive = false
    private(set) var aiNotes: [String] = []
    private(set) var isCapturing = false
    private(set) var captureFlashTick = 0
    private(set) var isRecording = false
    private(set) var recordingSeconds: TimeInterval = 0
    private(set) var videoFPS: Double = 30
    private(set) var lastCapture: CaptureItem?
    private(set) var bestShotMessage: String?
    private(set) var focusIndicator: (point: CGPoint, id: Int)?
    var showProControls = false
    var errorMessage: String?

    let director = AIDirector()
    let motion = MotionMonitor()
    let advisor = CreativeAdvisor()
    let settings = AppSettings.shared
    let library = CaptureLibrary.shared

    /// Effective shooting profile (Auto AI follows the detected scene).
    var effectiveSceneTitle: String {
        mode == .autoAI ? analysis.sceneType.title : mode.title.capitalized
    }

    var isMacroActive: Bool {
        // On macro-capable iPhones the virtual device silently switches to the ultra wide when
        // you get close while still reporting ≥1× zoom. That's how we know macro is engaged.
        telemetry.activeLens == .ultraWide && telemetry.displayZoom >= 0.95
    }

    // MARK: Private

    @ObservationIgnored private let service = CameraService()
    @ObservationIgnored private let analyzer = SceneAnalyzer()
    @ObservationIgnored private let engine = AutoCameraEngine()
    @ObservationIgnored private let coach = CompositionCoach()
    @ObservationIgnored private let debouncer = GuidanceDebouncer()
    @ObservationIgnored private let recorder = VideoRecorder()
    @ObservationIgnored weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored private var shutterPriorityActive = false
    @ObservationIgnored private var recordingTimer: Timer?
    @ObservationIgnored private var lastAdvisorUpdate: TimeInterval = 0
    @ObservationIgnored private var focusCounter = 0
    @ObservationIgnored private var userFocusLockUntil: TimeInterval = 0

    var session: AVCaptureSession { service.session }

    init() {
        service.onFrame = { @Sendable [analyzer, recorder] sample, device in
            if recorder.isRecording { recorder.appendVideo(sample) }
            analyzer.submit(sample, device: device)
        }
        service.onAudio = { @Sendable [recorder] sample in recorder.appendAudio(sample) }
        service.onConfigured = { [weak self] caps, pos in
            self?.capabilities = caps
            self?.position = pos
            if let conn = self?.previewLayer?.connection, conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
        }
        service.onRuntimeError = { [weak self] msg in self?.errorMessage = msg }
        service.onSubjectAreaChange = { [weak self] in
            guard let self, ProcessInfo.processInfo.systemUptime > self.userFocusLockUntil else { return }
            if self.overrides.focusPosition == nil { self.service.resetFocusAndExposure() }
        }
        analyzer.onResult = { @Sendable [weak self] result in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(result) } }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyThermalPolicy() }
        }
    }

    // MARK: Lifecycle

    func start() async {
        switch CameraService.authorizationStatus {
        case .notDetermined:
            state = .needsPermission
            guard await CameraService.requestAccess() else { state = .denied; return }
        case .denied, .restricted:
            state = .denied; return
        default: break
        }
        do {
            try await service.start(position: position, video: mode.isVideo)
            state = .running
            motion.start()
            aiStatus = "Analyzing scene"
            applyThermalPolicy()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func pause() {
        if isRecording { toggleRecording() }
        service.stop()
        motion.stop()
    }

    func resume() {
        guard state == .running else { return }
        service.resume()
        motion.start()
    }

    private func applyThermalPolicy() {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: analyzer.targetFPS = 3
        case .serious: analyzer.targetFPS = 6
        default: analyzer.targetFPS = isRecording ? 8 : 12
        }
    }

    // MARK: Analysis loop

    private func handle(_ a: SceneAnalysis) {
        analysis = a
        telemetry = a.telemetry

        let canZoomIn = capabilities.lenses.contains { $0.displayFactor > a.telemetry.displayZoom * 1.2 }
        let canZoomOut = capabilities.lenses.contains { $0.displayFactor < a.telemetry.displayZoom * 0.85 }
        let ctx = CompositionCoach.Context(analysis: a, mode: mode, levelAngle: motion.levelAngle, pitch: motion.pitch,
                                           orientation: motion.orientation, shake: motion.shake, isFront: position == .front,
                                           canZoomIn: canZoomIn, canZoomOut: canZoomOut)
        composition = coach.evaluate(ctx)
        let top = settings.guidance == .off ? nil
            : composition.guidance.first(where: { settings.guidance == .detailed || $0.priority >= 35 || $0.kind == .ready })
        guidance = debouncer.update(top, now: a.timestamp)

        let decision = engine.decide(.init(analysis: a, mode: mode, capabilities: capabilities, overrides: overrides,
                                           settings: settings, isRecording: isRecording, directorActive: director.isActive,
                                           isFront: position == .front, shake: motion.shake))
        apply(decision, analysis: a)

        if director.update(analysis: a, composition: composition, steady: motion.isSteady,
                           autoCapture: settings.directorAutoCapture, delay: settings.directorDelay,
                           captureBusy: isCapturing || mode.isVideo) {
            Task { await capturePhoto(triggeredByDirector: true) }
        }

        if a.timestamp - lastAdvisorUpdate > 1 {
            lastAdvisorUpdate = a.timestamp
            advisor.update(analysis: a, mode: mode)
        }
    }

    private func apply(_ d: AutoCameraEngine.Decision, analysis a: SceneAnalysis) {
        aiStatus = d.status
        hdrActive = d.hdrActive
        aiNotes = d.notes

        if let poi = d.pointOfInterest, ProcessInfo.processInfo.systemUptime > userFocusLockUntil,
           let dp = devicePoint(fromNormalized: poi, aspect: a.bufferAspect) {
            service.setPointsOfInterest(dp)
        }
        if let bias = d.exposureBias, !shutterPriorityActive { service.setExposureBias(bias) }
        if let wb = d.whiteBalanceKelvin { service.setWhiteBalance(kelvin: wb) }

        if let shutter = d.shutterPriority {
            let iso = engine.isoForShutter(shutter, telemetry: a.telemetry, isoRange: capabilities.isoRange)
            service.setManualExposure(iso: iso, shutter: shutter)
            shutterPriorityActive = true
        } else if shutterPriorityActive, overrides.iso == nil, overrides.shutterSeconds == nil {
            shutterPriorityActive = false
            engine.clearShutterPriority()
            service.setManualExposure(iso: nil, shutter: nil)
        }

        if let fps = d.videoFPS, mode.isVideo, !isRecording, overrides.isEmpty {
            videoFPS = fps
            service.setVideoFrameRate(fps)
        }

        if let z = d.zoom {
            if z.auto {
                service.setZoom(z.stop.factor, animated: true, rate: isRecording ? 1.5 : 6)
                director.noteZoomActivity()
                zoomSuggestion = nil
                aiStatus = z.reason
            } else {
                zoomSuggestion = z
            }
        } else if zoomSuggestion != nil, abs((zoomSuggestion?.stop.displayFactor ?? 0) - a.telemetry.displayZoom) < 0.05 {
            zoomSuggestion = nil
        }

        if mode != .autoAI, mode != .pro, !mode.isVideo, a.sceneConfidence > 0.7,
           a.sceneType.recommendedMode != .autoAI, a.sceneType.recommendedMode != mode {
            if settings.autoModeSwitching { setMode(a.sceneType.recommendedMode) } else { modeSuggestion = a.sceneType.recommendedMode }
        } else {
            modeSuggestion = nil
        }
    }

    // MARK: Coordinates

    /// Rect of the (portrait) camera buffer inside a view of `size` with aspect-fill.
    static func imageRect(in size: CGSize, aspect: CGFloat) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else { return .zero }
        let viewAspect = size.width / size.height
        if viewAspect > aspect {
            let h = size.width / aspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        } else {
            let w = size.height * aspect
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        }
    }

    private func devicePoint(fromNormalized p: CGPoint, aspect: CGFloat) -> CGPoint? {
        guard let layer = previewLayer else { return nil }
        let r = Self.imageRect(in: layer.bounds.size, aspect: aspect)
        let lp = CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)
        return layer.captureDevicePointConverted(fromLayerPoint: lp)
    }

    // MARK: User controls

    func tapToFocus(at point: CGPoint, lock: Bool) {
        guard let layer = previewLayer else { return }
        let dp = layer.captureDevicePointConverted(fromLayerPoint: point)
        service.focus(at: dp, lock: lock)
        userFocusLockUntil = ProcessInfo.processInfo.systemUptime + (lock ? .infinity : 5)
        focusCounter += 1
        focusIndicator = (point, focusCounter)
        haptic(.light)
    }

    func clearFocusLock() {
        userFocusLockUntil = 0
        service.resetFocusAndExposure()
    }

    var wideFactor: CGFloat { capabilities.lenses.first { $0.displayFactor == 1 }?.factor ?? 1 }

    func setZoom(display: CGFloat, animated: Bool, fromUser: Bool = true) {
        let factor = display * wideFactor
        if fromUser { engine.noteUserZoom(now: CACurrentMediaTime()); director.noteZoomActivity() }
        service.setZoom(factor, animated: animated)
        telemetry.displayZoom = min(max(display, capabilities.minZoom / wideFactor), capabilities.maxZoom / wideFactor)
    }

    func select(_ stop: LensStop) {
        engine.noteUserZoom(now: CACurrentMediaTime())
        director.noteZoomActivity()
        service.setZoom(stop.factor, animated: true, rate: 12)
        haptic(.light)
    }

    func acceptZoomSuggestion() {
        guard let z = zoomSuggestion else { return }
        service.setZoom(z.stop.factor, animated: true)
        director.noteZoomActivity()
        zoomSuggestion = nil
        haptic(.light)
    }

    func dismissZoomSuggestion() { zoomSuggestion = nil; engine.noteUserZoom(now: CACurrentMediaTime()) }

    func setMode(_ m: ShootingMode) {
        guard m != mode else { return }
        let wasVideo = mode.isVideo
        mode = m
        modeSuggestion = nil
        engine.reset()
        showProControls = m == .pro
        if m != .pro, !overrides.isEmpty { resetOverrides() }
        if wasVideo != m.isVideo {
            Task {
                do { try await service.setVideoMode(m.isVideo) } catch { errorMessage = error.localizedDescription }
            }
        }
        if m == .macro { setZoom(display: 1, animated: true, fromUser: false) }
        haptic(.selection)
    }

    func switchCamera() {
        Task {
            do {
                try await service.switchCamera()
                analyzer.reset()
                engine.reset()
            } catch { errorMessage = error.localizedDescription }
        }
        haptic(.medium)
    }

    func cycleFlash() {
        let all = FlashSetting.allCases
        flash = all[(all.firstIndex(of: flash)! + 1) % all.count]
        haptic(.light)
    }

    // Manual (Pro) overrides — each one fully disables the matching automatic behaviour.
    func setEV(_ v: Float?) { overrides.exposureBias = v; service.setExposureBias(v ?? 0) }
    func setISO(_ v: Float?) { overrides.iso = v; applyManualExposure() }
    func setShutter(_ v: Double?) { overrides.shutterSeconds = v; applyManualExposure() }
    func setWhiteBalance(_ k: Float?) { overrides.whiteBalanceKelvin = k; service.setWhiteBalance(kelvin: k) }
    func setFocus(_ p: Float?) { overrides.focusPosition = p; service.setFocusPosition(p) }
    func setManualZoomLock(_ locked: Bool) { overrides.zoom = locked ? telemetry.displayZoom : nil }

    private func applyManualExposure() {
        shutterPriorityActive = false
        engine.clearShutterPriority()
        service.setManualExposure(iso: overrides.iso, shutter: overrides.shutterSeconds)
    }

    func resetOverrides() {
        overrides = ManualOverrides()
        service.setManualExposure(iso: nil, shutter: nil)
        service.setExposureBias(0)
        service.setWhiteBalance(kelvin: nil)
        service.setFocusPosition(nil)
    }

    func setVideoFPS(_ fps: Double) {
        videoFPS = fps
        service.setVideoFrameRate(fps)
    }

    func applyIdea(_ action: CreativeAdvisor.Idea.Action) {
        switch action {
        case .exposure(let ev): setEV(ev)
        case .mode(let m): setMode(m)
        case .zoom(let z): setZoom(display: z, animated: true)
        case .portraitBlur: settings.autoEnhanceOnCapture = true
        }
        advisor.dismissCurrentIdea()
    }

    // MARK: Capture

    func shutterPressed() {
        if mode.isVideo { toggleRecording() } else { Task { await capturePhoto(triggeredByDirector: false) } }
    }

    func capturePhoto(triggeredByDirector: Bool) async {
        guard !isCapturing, state == .running else { return }
        isCapturing = true
        captureFlashTick += 1
        haptic(.medium)
        defer { isCapturing = false }

        let a = analysis
        let scene = a.sceneType
        var req = CameraService.PhotoRequest()
        req.heif = settings.preferHEIF
        req.raw = settings.captureRAW && capabilities.supportsRAW
        req.flash = flash
        // Flash can't light a landscape or a sunset; don't let "auto" fire it there.
        if flash == .auto, [.landscape, .sunset, .architecture].contains(scene) || (scene == .night && a.primary == nil) { req.flash = .off }
        req.highResolution = [.landscape, .pro, .macro].contains(mode) || (mode == .autoAI && [.landscape, .architecture, .document].contains(scene))
        req.depth = mode == .portrait || scene == .portrait
        req.prioritization = mode == .action ? .balanced : .quality

        let wantsBurst = settings.bestShotBurst && !req.raw && req.flash != .on
            && (a.faces.count >= 1 || [.group, .pet, .action].contains(scene) || mode == .group || mode == .action)
        let tele = telemetry

        do {
            let shots: [CapturedPhoto]
            if wantsBurst {
                shots = try await captureBurst(base: req, count: a.faces.count >= 3 || mode == .group ? 5 : 4)
            } else {
                shots = [try await service.capturePhoto(req)]
            }
            guard !shots.isEmpty else { return }

            // Score off the main thread; pick the best frame.
            let ranked: [(CapturedPhoto, PhotoScore?)] = await Task.detached(priority: .userInitiated) {
                shots.map { ($0, PhotoScorer.score(data: $0.data)) }
                    .sorted { ($0.1?.overall ?? 0) > ($1.1?.overall ?? 0) }
            }.value
            let best = ranked[0]
            let alternates = ranked.dropFirst().map { ($0.0.data, $0.1?.overall ?? 0) }
            let item = library.addPhoto(original: best.0.data, raw: best.0.rawData, alternates: Array(alternates),
                                        score: best.1, scene: a.sceneType, mode: mode, telemetry: tele,
                                        saveToPhotos: settings.saveToPhotos)
            lastCapture = item
            if ranked.count > 1 {
                bestShotMessage = "Best Shot picked 1 of \(ranked.count)" + ((best.1?.moment ?? 1) > 0.6 && a.faces.count > 1 ? " · everyone's eyes open" : "")
                Task { try? await Task.sleep(for: .seconds(2.5)); bestShotMessage = nil }
            }
            if settings.autoEnhanceOnCapture { enhanceInBackground(item, data: best.0.data, scene: a.sceneType) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func captureBurst(base: CameraService.PhotoRequest, count: Int) async throws -> [CapturedPhoto] {
        var req = base
        req.prioritization = .balanced
        req.highResolution = false
        let service = self.service
        let r = req
        return try await withThrowingTaskGroup(of: (Int, CapturedPhoto?).self) { group in
            for i in 0..<count {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(i * 140))
                    return (i, try? await service.capturePhoto(r))
                }
            }
            var out: [(Int, CapturedPhoto)] = []
            for try await (i, p) in group { if let p { out.append((i, p)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func enhanceInBackground(_ item: CaptureItem, data: Data, scene: SceneType) {
        let options = EnhancementOptions.defaults(for: settings.style)
        Task.detached(priority: .utility) {
            let engine = EnhancementEngine.shared
            guard let out = engine.enhance(data: data, options: options, scene: scene), let encoded = engine.encodeHEIF(out) else { return }
            await MainActor.run { CaptureLibrary.shared.setEnhanced(encoded, options: options, for: item) }
        }
    }

    // MARK: Video

    func toggleRecording() {
        if isRecording {
            isRecording = false
            recordingTimer?.invalidate()
            applyThermalPolicy()
            haptic(.medium)
            Task {
                if let url = await recorder.stop() {
                    library.addVideo(url: url, mode: mode, saveToPhotos: settings.saveToPhotos)
                } else {
                    errorMessage = "Recording could not be saved."
                }
            }
        } else {
            do {
                try recorder.start(rotationDegrees: service.captureRotationRelativeToPortrait)
                isRecording = true
                recordingSeconds = 0
                applyThermalPolicy()
                haptic(.heavy)
                let start = Date()
                recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.recordingSeconds = Date().timeIntervalSince(start) }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Haptics

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard settings.haptics else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private enum SelectionHaptic { case selection }
    private func haptic(_ s: SelectionHaptic) {
        guard settings.haptics else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
