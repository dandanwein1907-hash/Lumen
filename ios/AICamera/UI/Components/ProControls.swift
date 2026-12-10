import SwiftUI

/// Manual controls. Every parameter shows "AUTO" (with the live AI/device value) until the user
/// touches it; tapping AUTO hands control back to the AI.
struct ProControlsPanel: View {
    @Bindable var camera: CameraController
    @State private var selected: Param = .ev

    enum Param: String, CaseIterable, Identifiable {
        case ev = "EV", iso = "ISO", shutter = "SHUTTER", wb = "WB", focus = "FOCUS", fps = "FPS"
        var id: String { rawValue }
    }

    private var params: [Param] {
        var p: [Param] = [.ev]
        if camera.capabilities.supportsCustomExposure { p += [.iso, .shutter] }
        if camera.capabilities.supportsCustomWhiteBalance { p.append(.wb) }
        if camera.capabilities.supportsManualFocus { p.append(.focus) }
        if camera.mode.isVideo { p.append(.fps) }
        return p
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 0) {
                ForEach(params) { p in
                    Button { selected = p } label: {
                        VStack(spacing: 2) {
                            Text(p.rawValue).font(Theme.label(9, .heavy)).foregroundStyle(selected == p ? Theme.accent : .white.opacity(0.6))
                            Text(valueLabel(p)).font(Theme.mono(11)).foregroundStyle(isManual(p) ? Theme.accent : .white)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            control(for: selected)
                .frame(height: 34)
        }
        .padding(12)
        .glass(16)
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func control(for p: Param) -> some View {
        HStack(spacing: 10) {
            Button {
                switch p {
                case .ev: camera.setEV(nil)
                case .iso: camera.setISO(nil)
                case .shutter: camera.setShutter(nil)
                case .wb: camera.setWhiteBalance(nil)
                case .focus: camera.setFocus(nil)
                case .fps: camera.setVideoFPS(30)
                }
            } label: {
                Text("AUTO").font(Theme.label(10, .heavy))
                    .foregroundStyle(isManual(p) ? .white : .black)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(isManual(p) ? AnyShapeStyle(.white.opacity(0.15)) : AnyShapeStyle(Theme.accent), in: Capsule())
            }
            switch p {
            case .ev:
                Slider(value: Binding(get: { Double(camera.overrides.exposureBias ?? camera.telemetry.exposureBias) },
                                      set: { camera.setEV(Float(($0 * 10).rounded() / 10)) }), in: -3...3)
            case .iso:
                let r = camera.capabilities.isoRange
                Slider(value: Binding(get: { log2(Double(camera.overrides.iso ?? camera.telemetry.iso).clamped(Double(r.lowerBound), Double(r.upperBound))) },
                                      set: { camera.setISO(Float(pow(2, $0))) }),
                       in: log2(Double(max(r.lowerBound, 1)))...log2(Double(max(r.upperBound, 2))))
            case .shutter:
                let stops = shutterStops
                if !stops.isEmpty {
                    Slider(value: Binding(get: {
                        let cur = camera.overrides.shutterSeconds ?? camera.telemetry.shutterSeconds
                        return Double(stops.enumerated().min { abs(log2($0.element) - log2(cur)) < abs(log2($1.element) - log2(cur)) }?.offset ?? 0)
                    }, set: { camera.setShutter(stops[Int($0.rounded())]) }), in: 0...Double(max(1, stops.count - 1)), step: 1)
                }
            case .wb:
                Slider(value: Binding(get: { Double(camera.overrides.whiteBalanceKelvin ?? camera.telemetry.colorTemperature).clamped(2500, 9000) },
                                      set: { camera.setWhiteBalance(Float(($0 / 50).rounded() * 50)) }), in: 2500...9000)
                    .tint(LinearGradient(colors: [.blue, .white, .orange], startPoint: .leading, endPoint: .trailing))
            case .focus:
                Slider(value: Binding(get: { Double(camera.overrides.focusPosition ?? camera.telemetry.lensPosition) },
                                      set: { camera.setFocus(Float($0)) }), in: 0...1)
            case .fps:
                Picker("FPS", selection: Binding(get: { camera.videoFPS }, set: { camera.setVideoFPS($0) })) {
                    Text("24").tag(24.0); Text("30").tag(30.0)
                    if camera.capabilities.maxVideoFrameRate >= 60 { Text("60").tag(60.0) }
                }
                .pickerStyle(.segmented)
                .disabled(camera.isRecording)
            }
        }
        .tint(Theme.accent)
    }

    private var shutterStops: [Double] {
        let all: [Double] = [1.0 / 8000, 1.0 / 4000, 1.0 / 2000, 1.0 / 1000, 1.0 / 500, 1.0 / 250, 1.0 / 125, 1.0 / 60,
                             1.0 / 30, 1.0 / 15, 1.0 / 8, 1.0 / 4, 1.0 / 2]
        let r = camera.capabilities.exposureDurationRange
        return all.filter { $0 >= r.lowerBound && $0 <= r.upperBound }
    }

    private func isManual(_ p: Param) -> Bool {
        switch p {
        case .ev: camera.overrides.exposureBias != nil
        case .iso: camera.overrides.iso != nil
        case .shutter: camera.overrides.shutterSeconds != nil
        case .wb: camera.overrides.whiteBalanceKelvin != nil
        case .focus: camera.overrides.focusPosition != nil
        case .fps: false
        }
    }

    private func valueLabel(_ p: Param) -> String {
        let t = camera.telemetry
        switch p {
        case .ev: return String(format: "%+.1f", camera.overrides.exposureBias ?? t.exposureBias)
        case .iso: return "\(Int(camera.overrides.iso ?? t.iso))"
        case .shutter:
            var tt = t; tt.shutterSeconds = camera.overrides.shutterSeconds ?? t.shutterSeconds
            return tt.shutterLabel
        case .wb: return "\(Int(camera.overrides.whiteBalanceKelvin ?? t.colorTemperature))K"
        case .focus: return String(format: "%.2f", camera.overrides.focusPosition ?? t.lensPosition)
        case .fps: return "\(Int(camera.videoFPS))"
        }
    }
}

extension Comparable {
    func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
