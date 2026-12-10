import AVFoundation
import CoreImage
import UIKit

/// Owns the AVCaptureSession and every hardware control. All mutation happens on `sessionQueue`.
/// Frames are delivered on `frameQueue` to `onFrame` (for AI analysis + video recording).
final class CameraService: NSObject, @unchecked Sendable {

    // MARK: Public surface

    let session = AVCaptureSession()
    /// Called on the frame queue for every frame. Keep work tiny; heavy work must hop queues.
    var onFrame: (@Sendable (CMSampleBuffer, AVCaptureDevice) -> Void)?
    var onAudio: (@Sendable (CMSampleBuffer) -> Void)?
    /// Called on main when the device / capability set changes.
    var onConfigured: ((HardwareCapabilities, CameraPosition) -> Void)?
    var onSubjectAreaChange: (() -> Void)?
    var onRuntimeError: ((String) -> Void)?

    private(set) var device: AVCaptureDevice?
    private(set) var capabilities = HardwareCapabilities()
    private(set) var position: CameraPosition = .back
    private(set) var isVideoConfiguration = false

    // MARK: Private

    private let sessionQueue = DispatchQueue(label: "ai.camera.session")
    private let frameQueue = DispatchQueue(label: "ai.camera.frames", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "ai.camera.audio")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var inFlight: [Int64: PhotoCaptureDelegate] = [:]
    private let inFlightLock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var isConfigured = false

    // MARK: Lifecycle

    static func requestAccess(audio: Bool = false) async -> Bool {
        let video = await AVCaptureDevice.requestAccess(for: .video)
        if audio { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        return video
    }

    static var authorizationStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }

    func start(position: CameraPosition = .back, video: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    if !self.isConfigured {
                        try self.configureSession(position: position, video: video)
                        self.isConfigured = true
                        self.installObservers()
                    }
                    if !self.session.isRunning { self.session.startRunning() }
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func resume() {
        sessionQueue.async { if self.isConfigured && !self.session.isRunning { self.session.startRunning() } }
    }

    // MARK: Configuration

    /// Prefer virtual multi-camera devices so iOS performs seamless *optical* lens switching
    /// (including automatic macro on supported iPhones) as we change zoom.
    private func discoverDevice(position: CameraPosition) -> AVCaptureDevice? {
        let pos: AVCaptureDevice.Position = position == .back ? .back : .front
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: pos)
        for t in types {
            if let d = discovery.devices.first(where: { $0.deviceType == t }) { return d }
        }
        return AVCaptureDevice.default(for: .video)
    }

    private func configureSession(position: CameraPosition, video: Bool) throws {
        guard let device = discoverDevice(position: position) else { throw CameraError.noCamera }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = video ? .inputPriority : .photo

        if let existing = videoInput { session.removeInput(existing) }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraError.configurationFailed("cannot add camera input") }
        session.addInput(input)
        videoInput = input
        self.device = device
        self.position = position
        self.isVideoConfiguration = video

        if !session.outputs.contains(photoOutput) {
            guard session.canAddOutput(photoOutput) else { throw CameraError.configurationFailed("cannot add photo output") }
            session.addOutput(photoOutput)
        }
        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: frameQueue)
            guard session.canAddOutput(videoOutput) else { throw CameraError.configurationFailed("cannot add video output") }
            session.addOutput(videoOutput)
        }

        if video {
            try configureVideoFormat(device: device, fps: 30)
            addAudioIfPossible()
        } else {
            removeAudio()
        }

        configurePhotoOutput(device: device)
        try configureDeviceDefaults(device)
        configureConnections()
        capabilities = readCapabilities(device)

        let caps = capabilities
        DispatchQueue.main.async { self.onConfigured?(caps, position) }
    }

    private func configurePhotoOutput(device: AVCaptureDevice) {
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported { photoOutput.isAppleProRAWEnabled = AppSettings.shared.captureRAW }
        if #available(iOS 17.0, *) {
            if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = true }
            if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
            if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = true }
        }
        // Depth delivery is deliberately left off: on multi-camera devices it constrains zoom and
        // lens switching. Portrait blur uses Vision person segmentation instead (works on every device).
        // Default to ~12MP for speed; larger dimensions are opted into per capture (landscape/pro).
        if let dims = preferredPhotoDimensions(device: device, maxPixels: .max) {
            photoOutput.maxPhotoDimensions = dims
        }
    }

    func preferredPhotoDimensions(device: AVCaptureDevice, maxPixels: Int32) -> CMVideoDimensions? {
        let all = device.activeFormat.supportedMaxPhotoDimensions
        let fitting = all.filter { Int64($0.width) * Int64($0.height) <= Int64(maxPixels) }
        return (fitting.isEmpty ? all : fitting).max { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) }
    }

    private func configureDeviceDefaults(_ device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = isVideoConfiguration }
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = true }
        device.isSubjectAreaChangeMonitoringEnabled = true
        device.automaticallyAdjustsVideoHDREnabled = true
        if device.isVirtualDevice {
            // Let iOS pick the best physical lens (handles macro + low light fallback) but don't
            // flap between lenses while recording.
            device.setPrimaryConstituentDeviceSwitchingBehavior(
                isVideoConfiguration ? .restricted : .auto,
                restrictedSwitchingBehaviorConditions: isVideoConfiguration ? [.videoZoomChanged, .focusModeChanged] : [])
            // Start at "1×" (the wide lens) rather than the ultra wide.
            let start = wideLensFactor(device)
            device.videoZoomFactor = min(max(start, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        }
    }

    private func configureConnections() {
        guard let device else { return }
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = position == .front
            }
            if conn.isVideoStabilizationSupported {
                if isVideoConfiguration {
                    let modes: [AVCaptureVideoStabilizationMode] = [.cinematicExtended, .cinematic, .standard]
                    conn.preferredVideoStabilizationMode = modes.first { device.activeFormat.isVideoStabilizationModeSupported($0) } ?? .auto
                } else {
                    conn.preferredVideoStabilizationMode = .off // lowest latency for analysis
                }
            }
            // UI is portrait-locked: keep analysis buffers portrait-upright so Vision
            // coordinates map 1:1 onto the preview. Recording compensates via a track transform.
            if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
        }
    }

    /// Choose a video format: 4K when the requested fps allows, otherwise 1080p. Prefers formats
    /// with cinematic stabilization and HDR.
    private func configureVideoFormat(device: AVCaptureDevice, fps: Double) throws {
        let candidates = device.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return false }
            guard (d.width == 3840 && d.height == 2160) || (d.width == 1920 && d.height == 1080) else { return false }
            return f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= fps }
        }
        func score(_ f: AVCaptureDevice.Format) -> Int {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            var s = d.width == 3840 ? 100 : 50
            if f.isVideoStabilizationModeSupported(.cinematicExtended) { s += 20 }
            if f.isVideoHDRSupported { s += 10 }
            if f.isMultiCamSupported { s += 1 }
            return s
        }
        guard let best = candidates.max(by: { score($0) < score($1) }) else { return }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = best
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
    }

    private func addAudioIfPossible() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              audioInput == nil,
              let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic),
              session.canAddInput(input) else { return }
        session.addInput(input)
        audioInput = input
        if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            session.addOutput(audioOutput)
        }
    }

    private func removeAudio() {
        if let a = audioInput { session.removeInput(a); audioInput = nil }
        if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self?.onRuntimeError?(err?.localizedDescription ?? "Camera error")
            if err?.code == .mediaServicesWereReset { self?.resume() }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            self?.resume()
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onSubjectAreaChange?()
        })
    }

    // MARK: Reconfiguration

    func switchCamera() async throws {
        let next: CameraPosition = position == .back ? .front : .back
        try await reconfigure(position: next, video: isVideoConfiguration)
    }

    func setVideoMode(_ video: Bool) async throws {
        guard video != isVideoConfiguration else { return }
        if video { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        try await reconfigure(position: position, video: video)
    }

    private func reconfigure(position: CameraPosition, video: Bool) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do { try self.configureSession(position: position, video: video); cont.resume() }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    /// Device rotation relative to the portrait buffers (0 when held upright portrait).
    var captureRotationRelativeToPortrait: CGFloat {
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        return angle - 90
    }

    func setVideoFrameRate(_ fps: Double) {
        sessionQueue.async {
            guard let device = self.device, self.isVideoConfiguration else { return }
            try? self.configureVideoFormat(device: device, fps: fps)
            self.configureConnections()
        }
    }

    // MARK: Capabilities

    func wideLensFactor(_ device: AVCaptureDevice) -> CGFloat {
        guard device.isVirtualDevice else { return 1 }
        let types = device.constituentDevices.map(\.deviceType)
        if types.first == .builtInUltraWideCamera, let first = device.virtualDeviceSwitchOverVideoZoomFactors.first {
            return CGFloat(truncating: first)
        }
        return 1
    }

    private func readCapabilities(_ device: AVCaptureDevice) -> HardwareCapabilities {
        var c = HardwareCapabilities()
        c.deviceName = device.localizedName
        c.hasVirtualDevice = device.isVirtualDevice
        c.minZoom = device.minAvailableVideoZoomFactor
        c.maxZoom = min(device.maxAvailableVideoZoomFactor, 15 * max(1, wideLensFactor(device)))
        c.lenses = lensStops(for: device)
        c.maxOpticalDisplayZoom = c.lenses.map(\.displayFactor).max() ?? 1
        c.supportsCustomExposure = device.isExposureModeSupported(.custom)
        c.isoRange = device.activeFormat.minISO...device.activeFormat.maxISO
        c.exposureDurationRange = device.activeFormat.minExposureDuration.seconds...device.activeFormat.maxExposureDuration.seconds
        c.supportsCustomWhiteBalance = device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        c.supportsManualFocus = device.isLockingFocusWithCustomLensPositionSupported
        c.supportsFlash = device.hasFlash && photoOutput.supportedFlashModes.contains(.on)
        c.supportsTorch = device.hasTorch
        c.supportsDepthDelivery = photoOutput.isDepthDataDeliverySupported
        c.supportsPortraitEffectsMatte = photoOutput.isPortraitEffectsMatteDeliverySupported
        c.supportsMacroAutoSwitch = device.isVirtualDevice && device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
            && device.minimumFocusDistance > 0 && device.minimumFocusDistance < 50
        c.minimumFocusDistanceMM = device.minimumFocusDistance
        c.maxPhotoDimensions = device.activeFormat.supportedMaxPhotoDimensions.max { $0.width * $0.height < $1.width * $1.height }
        c.maxVideoFrameRate = device.formats.flatMap(\.videoSupportedFrameRateRanges).map(\.maxFrameRate).max() ?? 30
        c.supportsCinematicStabilization = device.formats.contains { $0.isVideoStabilizationModeSupported(.cinematicExtended) }
        c.supportsHDRVideo = device.formats.contains { $0.isVideoHDRSupported }
        c.supportsRAW = !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        return c
    }

    /// Real optical lenses (from `virtualDeviceSwitchOverVideoZoomFactors`) plus sensor-crop
    /// stops iOS reports as native-resolution ("optical quality") on 48MP sensors.
    private func lensStops(for device: AVCaptureDevice) -> [LensStop] {
        let wide = wideLensFactor(device)
        func display(_ f: CGFloat) -> CGFloat { (f / wide * 10).rounded() / 10 }
        func kind(_ t: AVCaptureDevice.DeviceType) -> LensStop.Kind {
            switch t {
            case .builtInUltraWideCamera: .ultraWide
            case .builtInTelephotoCamera: .telephoto
            default: .wide
            }
        }
        var stops: [LensStop] = []
        if device.isVirtualDevice {
            let factors = [CGFloat(1)] + device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            for (i, constituent) in device.constituentDevices.enumerated() where i < factors.count {
                let f = factors[i]
                stops.append(LensStop(kind: kind(constituent.deviceType), factor: f, displayFactor: display(f),
                                      equivalentFocalLength: Int((26 * display(f)).rounded())))
            }
        } else {
            stops.append(LensStop(kind: .wide, factor: 1, displayFactor: 1, equivalentFocalLength: position == .back ? 26 : nil))
        }
        // 2× from the 48MP main sensor center crop (iPhone 14 Pro and later).
        let crops = device.activeFormat.secondaryNativeResolutionZoomFactors.map { CGFloat($0) }
        for crop in crops {
            let f = wide * crop
            if !stops.contains(where: { abs($0.factor - f) < 0.05 }) {
                stops.append(LensStop(kind: .wide, factor: f, displayFactor: display(f), equivalentFocalLength: Int((26 * display(f)).rounded())))
            }
        }
        return stops.sorted { $0.factor < $1.factor }
    }

    // MARK: Controls (all clamp to hardware limits)

    private func withDevice(_ body: @escaping (AVCaptureDevice) throws -> Void) {
        sessionQueue.async {
            guard let device = self.device else { return }
            do { try device.lockForConfiguration() } catch { return }
            try? body(device)
            device.unlockForConfiguration()
        }
    }

    func setZoom(_ factor: CGFloat, animated: Bool, rate: Float = 8) {
        withDevice { d in
            let clamped = min(max(factor, d.minAvailableVideoZoomFactor), min(d.maxAvailableVideoZoomFactor, self.capabilities.maxZoom))
            if animated { d.ramp(toVideoZoomFactor: clamped, withRate: rate) } else { d.videoZoomFactor = clamped }
        }
    }

    /// `point` is in capture-device space (0..1, landscape, origin top-left).
    func focus(at point: CGPoint, lock: Bool = false) {
        withDevice { d in
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
            let mode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
            if d.isFocusModeSupported(mode) { d.focusMode = mode }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = point }
            if d.exposureMode != .custom, d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = lock ? .autoExpose : .continuousAutoExposure
            }
        }
    }

    /// Track a subject without overriding user-locked focus.
    func setPointsOfInterest(_ point: CGPoint) {
        withDevice { d in
            if d.focusMode != .locked, d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = point
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            }
            if d.exposureMode == .continuousAutoExposure, d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = point
                d.exposureMode = .continuousAutoExposure
            }
        }
    }

    func resetFocusAndExposure() {
        withDevice { d in
            let center = CGPoint(x: 0.5, y: 0.5)
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = center }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = center }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
        }
    }

    func setExposureBias(_ bias: Float) {
        withDevice { d in
            let b = min(max(bias, d.minExposureTargetBias), d.maxExposureTargetBias)
            d.setExposureTargetBias(b, completionHandler: nil)
        }
    }

    /// Manual ISO / shutter. Pass nil for both to return to auto exposure.
    func setManualExposure(iso: Float?, shutter: Double?) {
        withDevice { d in
            guard iso != nil || shutter != nil else {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                return
            }
            guard d.isExposureModeSupported(.custom) else { return }
            let f = d.activeFormat
            let isoV = min(max(iso ?? d.iso, f.minISO), f.maxISO)
            var dur = shutter.map { CMTime(seconds: $0, preferredTimescale: 1_000_000) } ?? d.exposureDuration
            dur = CMTimeClampToRange(dur, range: CMTimeRange(start: f.minExposureDuration, end: f.maxExposureDuration))
            d.setExposureModeCustom(duration: dur, iso: isoV, completionHandler: nil)
        }
    }

    /// Kelvin white balance. nil returns to auto.
    func setWhiteBalance(kelvin: Float?, tint: Float = 0) {
        withDevice { d in
            guard let kelvin else {
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                return
            }
            guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            var gains = d.deviceWhiteBalanceGains(for: .init(temperature: kelvin, tint: tint))
            let maxG = d.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), maxG)
            gains.greenGain = min(max(gains.greenGain, 1), maxG)
            gains.blueGain = min(max(gains.blueGain, 1), maxG)
            d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    /// Manual focus lens position 0 (near) – 1 (far). nil returns to continuous AF.
    func setFocusPosition(_ position: Float?) {
        withDevice { d in
            guard let position else {
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                return
            }
            guard d.isLockingFocusWithCustomLensPositionSupported else { return }
            d.setFocusModeLocked(lensPosition: min(max(position, 0), 1), completionHandler: nil)
        }
    }

    func setTorch(_ on: Bool) {
        withDevice { d in
            guard d.hasTorch, d.isTorchAvailable else { return }
            if on { try d.setTorchModeOn(level: 0.6) } else { d.torchMode = .off }
        }
    }

    // MARK: Photo capture

    struct PhotoRequest {
        var flash: FlashSetting = .auto
        var prioritization: AVCapturePhotoOutput.QualityPrioritization = .quality
        var highResolution = false
        var raw = false
        var heif = true
        var depth = false
    }

    func capturePhoto(_ request: PhotoRequest) async throws -> CapturedPhoto {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CapturedPhoto, Error>) in
            sessionQueue.async {
                guard let device = self.device else { cont.resume(throwing: CameraError.noCamera); return }
                let settings = self.makeSettings(request, device: device)
                if let conn = self.photoOutput.connection(with: .video) {
                    let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                    if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
                    if conn.isVideoMirroringSupported {
                        conn.automaticallyAdjustsVideoMirroring = false
                        conn.isVideoMirrored = self.position == .front
                    }
                }
                let id = settings.uniqueID
                let delegate = PhotoCaptureDelegate(isFront: self.position == .front) { [weak self] result in
                    self?.inFlightLock.lock(); self?.inFlight[id] = nil; self?.inFlightLock.unlock()
                    cont.resume(with: result)
                }
                self.inFlightLock.lock(); self.inFlight[id] = delegate; self.inFlightLock.unlock()
                self.photoOutput.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    private func makeSettings(_ r: PhotoRequest, device: AVCaptureDevice) -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        let processed: [String: Any] = r.heif && photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc] : [AVVideoCodecKey: AVVideoCodecType.jpeg]
        if r.raw, let rawType = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            ?? photoOutput.availableRawPhotoPixelFormatTypes.first {
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: processed)
        } else {
            settings = AVCapturePhotoSettings(format: processed)
        }
        let maxPixels: Int32 = r.highResolution ? .max : 12_600_000
        if let dims = preferredPhotoDimensions(device: device, maxPixels: maxPixels) { settings.maxPhotoDimensions = dims }
        let prio = min(r.prioritization.rawValue, photoOutput.maxPhotoQualityPrioritization.rawValue)
        settings.photoQualityPrioritization = AVCapturePhotoOutput.QualityPrioritization(rawValue: prio) ?? .balanced
        if device.hasFlash, photoOutput.supportedFlashModes.contains(r.flash.avMode) { settings.flashMode = r.flash.avMode }
        if r.depth, photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            if photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
                settings.embedsPortraitEffectsMatteInPhoto = true
            }
        }
        if let format = settings.availablePreviewPhotoPixelFormatTypes.first {
            settings.previewPhotoFormat = [kCVPixelBufferPixelFormatTypeKey as String: format,
                                           kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 320]
        }
        return settings
    }
}

// MARK: - Frame delivery

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput { onAudio?(sampleBuffer); return }
        guard let device else { return }
        onFrame?(sampleBuffer, device)
    }
}

// MARK: - Photo delegate

struct CapturedPhoto {
    var data: Data
    var rawData: Data?
    var isFront: Bool
    var hasDepth: Bool
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let isFront: Bool
    private let completion: (Result<CapturedPhoto, Error>) -> Void
    private var processed: Data?
    private var raw: Data?
    private var hasDepth = false
    private var error: Error?

    init(isFront: Bool, completion: @escaping (Result<CapturedPhoto, Error>) -> Void) {
        self.isFront = isFront
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { self.error = error; return }
        if photo.isRawPhoto { raw = photo.fileDataRepresentation() }
        else {
            processed = photo.fileDataRepresentation()
            hasDepth = photo.depthData != nil
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let data = processed {
            completion(.success(CapturedPhoto(data: data, rawData: raw, isFront: isFront, hasDepth: hasDepth)))
        } else {
            completion(.failure(CameraError.captureFailed((error ?? self.error)?.localizedDescription ?? "no image data")))
        }
    }
}
