import AVFoundation
import SwiftUI

struct CameraScreen: View {
    @State private var camera = CameraController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showGallery = false
    @State private var showSettings = false
    @State private var showTelemetry = false
    @State private var pinchStartZoom: CGFloat = 1
    @State private var focusLocked = false
    @State private var flashOpacity = 0.0

    private var settings: AppSettings { camera.settings }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.state {
            case .denied:
                PermissionView(denied: true) { Task { await camera.start() } }
            case .failed(let msg):
                PermissionView(denied: false, message: msg) { Task { await camera.start() } }
            default:
                cameraLayer
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .task { await camera.start() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: camera.resume()
            case .background: camera.pause()
            default: break
            }
        }
        .fullScreenCover(isPresented: $showGallery) { GalleryView(library: camera.library, initial: camera.lastCapture) }
        .sheet(isPresented: $showSettings) { SettingsView(camera: camera).presentationDetents([.large]) }
        .alert("Camera", isPresented: Binding(get: { camera.errorMessage != nil }, set: { if !$0 { camera.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(camera.errorMessage ?? "") }
    }

    // MARK: Layers

    private var cameraLayer: some View {
        ZStack {
            GeometryReader { geo in
                ZStack {
                    CameraPreview(session: camera.session,
                                  onLayer: { camera.previewLayer = $0 },
                                  onTap: { p in focusLocked = false; camera.tapToFocus(at: p, lock: false) },
                                  onLongPress: { p in focusLocked = true; camera.tapToFocus(at: p, lock: true) },
                                  onPinch: { scale, began in
                                      if began { pinchStartZoom = camera.telemetry.displayZoom }
                                      camera.setZoom(display: pinchStartZoom * scale, animated: false)
                                  })

                    CompositionOverlay(analysis: camera.analysis, composition: camera.composition,
                                       showGrid: settings.showGrid, showLevel: settings.showLevel,
                                       showSubjects: settings.showSubjectBoxes && settings.guidance != .off,
                                       levelAngle: camera.motion.levelAngle, orientation: camera.motion.orientation)

                    if let f = camera.focusIndicator {
                        FocusSquare(locked: focusLocked).position(f.point).id(f.id)
                    }

                    Color.black.opacity(flashOpacity).allowsHitTesting(false)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
            .onChange(of: camera.captureFlashTick) { _, _ in
                flashOpacity = 0.85
                withAnimation(.easeOut(duration: 0.25)) { flashOpacity = 0 }
            }

            VStack(spacing: 0) {
                topBar
                Spacer()
                assistantStack
                    .padding(.bottom, 10)
                bottomControls
            }
        }
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack {
                IconButton(symbol: camera.flash.symbol, tint: camera.flash == .on ? Theme.accent : .white,
                           rotation: camera.motion.iconRotation) { camera.cycleFlash() }
                    .opacity(camera.capabilities.supportsFlash && !camera.mode.isVideo ? 1 : 0.3)
                    .disabled(!camera.capabilities.supportsFlash || camera.mode.isVideo)
                Spacer()
                if camera.isRecording {
                    RecordingBadge(seconds: camera.recordingSeconds, fps: camera.videoFPS)
                } else {
                    AIStatusPill(text: camera.aiStatus, scene: camera.analysis.sceneType, directorOn: camera.director.isActive,
                                 hdr: camera.hdrActive, macro: camera.isMacroActive)
                        .onTapGesture { withAnimation { showTelemetry.toggle() } }
                }
                Spacer()
                IconButton(symbol: "gearshape", rotation: camera.motion.iconRotation) { showSettings = true }
            }
            if showTelemetry || camera.mode == .pro { telemetryRow.transition(.opacity) }
            if let phase = camera.advisor.lightPhase.title {
                HStack(spacing: 5) {
                    Image(systemName: "sun.haze.fill").font(.system(size: 10))
                    Text(phase).font(Theme.label(11, .medium))
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .glass()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private var telemetryRow: some View {
        let t = camera.telemetry
        return HStack(spacing: 14) {
            Text("ISO \(Int(t.iso))")
            Text(t.shutterLabel)
            Text(String(format: "%+.1f EV", t.exposureBias))
            Text("\(Int(t.colorTemperature))K")
            Text(lensName(t.activeLens))
        }
        .font(Theme.mono(10))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 12).padding(.vertical, 5)
        .glass()
    }

    private func lensName(_ k: LensStop.Kind) -> String {
        switch k {
        case .ultraWide: "ULTRA WIDE"
        case .wide: "WIDE"
        case .telephoto: "TELE"
        }
    }

    @ViewBuilder
    private var assistantStack: some View {
        VStack(spacing: 8) {
            if let msg = camera.bestShotMessage {
                Label(msg, systemImage: "sparkles").font(Theme.label(12, .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6).glass().transition(.opacity)
            }
            if let idea = camera.advisor.idea, !camera.isRecording, settings.guidance != .off {
                IdeaCard(idea: idea,
                         onApply: idea.action.map { a in { camera.applyIdea(a) } },
                         onDismiss: { withAnimation { camera.advisor.dismissCurrentIdea() } })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }
            if let m = camera.modeSuggestion {
                SuggestionChip(icon: m.symbol, text: "Looks like \(m.title.capitalized)", actionTitle: "Switch",
                               onAccept: { camera.setMode(m) }, onDismiss: {})
            }
            if let z = camera.zoomSuggestion {
                SuggestionChip(icon: "camera.aperture", text: z.reason, actionTitle: "\(z.stop.label)×",
                               onAccept: { camera.acceptZoomSuggestion() }, onDismiss: { camera.dismissZoomSuggestion() })
            }
            if camera.director.isActive {
                DirectorPanel(director: camera.director, autoCapture: settings.directorAutoCapture)
            } else if let g = camera.guidance, settings.guidance != .off {
                GuidanceBanner(guidance: g)
            }
            if camera.showProControls { ProControlsPanel(camera: camera).transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: camera.guidance?.id)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: camera.zoomSuggestion)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: camera.showProControls)
    }

    private var bottomControls: some View {
        VStack(spacing: 14) {
            ZStack {
                if camera.position == .back, camera.capabilities.lenses.count > 1 {
                    ZoomControl(lenses: camera.capabilities.lenses, displayZoom: camera.telemetry.displayZoom,
                                activeLens: camera.telemetry.activeLens, suggested: camera.zoomSuggestion?.stop,
                                onSelect: { camera.select($0) })
                }
                HStack {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { camera.director.isActive.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .bold))
                            Text("Director").font(Theme.label(11, .bold))
                        }
                        .foregroundStyle(camera.director.isActive ? .black : .white)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(camera.director.isActive ? AnyShapeStyle(Theme.ai) : AnyShapeStyle(.black.opacity(0.35)), in: Capsule())
                    }
                    .accessibilityLabel("AI Director")
                    .accessibilityValue(camera.director.isActive ? "On" : "Off")
                    Spacer()
                    IconButton(symbol: "slider.horizontal.3", tint: camera.showProControls ? Theme.accent : .white, size: 32) {
                        withAnimation { camera.showProControls.toggle() }
                    }
                }
                .padding(.horizontal, 14)
            }

            ModeSelector(selected: camera.mode) { camera.setMode($0) }

            HStack {
                Button { showGallery = true } label: {
                    Group {
                        if let thumb = camera.library.latestThumbnail {
                            Image(uiImage: thumb).resizable().scaledToFill()
                        } else {
                            Color.white.opacity(0.1)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .rotationEffect(camera.motion.iconRotation)
                    .animation(.spring(response: 0.4, dampingFraction: 0.75), value: camera.motion.iconRotation)
                }
                .accessibilityLabel("Gallery")
                Spacer()
                ShutterButton(isVideo: camera.mode.isVideo, isRecording: camera.isRecording, isBusy: camera.isCapturing,
                              directorProgress: camera.director.countdownProgress) { camera.shutterPressed() }
                Spacer()
                IconButton(symbol: "arrow.triangle.2.circlepath", size: 52, rotation: camera.motion.iconRotation) { camera.switchCamera() }
                    .disabled(camera.isRecording)
                    .accessibilityLabel("Switch camera")
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 8)
        }
        .padding(.top, 10)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }
}

struct RecordingBadge: View {
    let seconds: TimeInterval
    let fps: Double
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(.red).frame(width: 7, height: 7)
            Text(String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)).font(Theme.mono(13)).foregroundStyle(.white)
            Text("\(Int(fps)) FPS").font(Theme.label(9, .heavy)).foregroundStyle(.white.opacity(0.7))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.red.opacity(0.35), in: Capsule())
    }
}

struct PermissionView: View {
    let denied: Bool
    var message: String?
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: denied ? "camera.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 44)).foregroundStyle(Theme.ai)
            Text(denied ? "Camera access needed" : "Camera unavailable").font(Theme.label(22, .bold)).foregroundStyle(.white)
            Text(denied ? "Lumen analyses the live camera feed entirely on your iPhone to help you frame, expose and capture better photos. Nothing is uploaded."
                        : (message ?? "Something went wrong starting the camera."))
                .font(Theme.label(15, .regular)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
            if denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .font(Theme.label(16, .bold)).foregroundStyle(.black)
                .padding(.horizontal, 22).padding(.vertical, 12).background(Theme.accent, in: Capsule())
            }
            Button("Try again", action: retry).font(Theme.label(15, .semibold)).foregroundStyle(.white.opacity(0.8))
        }
        .padding(32)
    }
}
