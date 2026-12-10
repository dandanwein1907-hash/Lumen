import SwiftUI

struct SettingsView: View {
    let camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(PhotoStyle.allCases) { style in
                        Button { settings.style = style } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.title).foregroundStyle(.white)
                                    Text(style.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if settings.style == style { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                        }
                    }
                } header: { Text("Your photography style") } footer: { Text("Used for AI enhancement and remembered on this device.") }

                Section("AI Assistant") {
                    Picker("Composition guidance", selection: $settings.guidance) {
                        ForEach(GuidanceLevel.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Rule-of-thirds grid", isOn: $settings.showGrid)
                    Toggle("Level", isOn: $settings.showLevel)
                    Toggle("Subject indicators", isOn: $settings.showSubjectBoxes)
                    Toggle("Automatic lens selection", isOn: $settings.autoLensSwitching)
                    Toggle("Automatic exposure tuning", isOn: $settings.autoExposureBias)
                    Toggle("Switch modes automatically", isOn: $settings.autoModeSwitching)
                }

                Section {
                    Toggle("Auto-capture when ready", isOn: $settings.directorAutoCapture)
                    if settings.directorAutoCapture {
                        VStack(alignment: .leading) {
                            Text("Capture delay: \(settings.directorDelay, specifier: "%.1f")s")
                            Slider(value: $settings.directorDelay, in: 0.5...5, step: 0.5)
                        }
                    }
                } header: { Text("AI Director") } footer: {
                    Text("The Director never takes a photo on its own unless auto-capture is on, and always shows a countdown first.")
                }

                Section("Capture") {
                    Toggle("Best Shot burst for people & pets", isOn: $settings.bestShotBurst)
                    Toggle("Auto-enhance after capture", isOn: $settings.autoEnhanceOnCapture)
                    Toggle("Save to Photos", isOn: $settings.saveToPhotos)
                    Toggle("HEIF (smaller files)", isOn: $settings.preferHEIF)
                    Toggle("Capture RAW / ProRAW", isOn: $settings.captureRAW)
                        .disabled(!camera.capabilities.supportsRAW)
                    Toggle("Haptics", isOn: $settings.haptics)
                }

                Section {
                    if camera.advisor.locationAuthorized {
                        Label("Precise golden-hour timing on", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                    } else {
                        Button("Enable precise golden-hour timing") { camera.advisor.enablePreciseGoldenHour() }
                    }
                } header: { Text("Golden Hour Assistant") } footer: {
                    Text("Optional. Your approximate location is used only on-device to compute the sun's position. Without it, light color measured by the camera is used.")
                }

                HardwareSection(caps: camera.capabilities)

                Section("Privacy") {
                    Label("All scene analysis runs on-device with Apple Vision and Core ML.", systemImage: "lock.shield")
                    Label("No photos, video or camera frames are ever uploaded.", systemImage: "icloud.slash")
                    Label("Originals are always preserved; enhancements are separate files.", systemImage: "doc.on.doc")
                }
                .font(.footnote)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .tint(Theme.accent)
        }
        .preferredColorScheme(.dark)
    }
}

/// Exactly what this iPhone's hardware exposes — the app never pretends otherwise.
struct HardwareSection: View {
    let caps: HardwareCapabilities

    var body: some View {
        Section {
            row("Camera", caps.deviceName)
            row("Optical lenses", caps.lenses.filter { $0.kind != .wide || $0.displayFactor == 1 }
                .map { "\($0.label)× \(name($0.kind))" }.joined(separator: ", "))
            let crops = caps.lenses.filter { $0.kind == .wide && $0.displayFactor != 1 }
            if !crops.isEmpty { row("Sensor-crop stops", crops.map { "\($0.label)×" }.joined(separator: ", ") + " (full-res crop, not optical)") }
            row("Digital zoom up to", String(format: "%.0f×", caps.maxZoom / max(1, caps.lenses.first { $0.displayFactor == 1 }?.factor ?? 1)))
            row("Automatic macro", caps.supportsMacroAutoSwitch ? "Yes (system lens switch)" : "No — closest focus \(caps.minimumFocusDistanceMM) mm")
            row("Manual ISO/shutter", caps.supportsCustomExposure ? "ISO \(Int(caps.isoRange.lowerBound))–\(Int(caps.isoRange.upperBound))" : "Not supported")
            row("Manual white balance", caps.supportsCustomWhiteBalance ? "Yes" : "No")
            row("Manual focus", caps.supportsManualFocus ? "Yes" : "No")
            row("Depth / Portrait matte", caps.supportsPortraitEffectsMatte ? "Yes" : (caps.supportsDepthDelivery ? "Depth only" : "No — Vision segmentation used"))
            row("Max photo", caps.maxPhotoDimensions.map { "\($0.width)×\($0.height)" } ?? "—")
            row("Max video frame rate", "\(Int(caps.maxVideoFrameRate)) fps")
            row("Cinematic stabilization", caps.supportsCinematicStabilization ? "Yes" : "Standard only")
            row("RAW", caps.supportsRAW ? "Yes" : "No")
        } header: { Text("Camera hardware") } footer: {
            Text("Smart HDR, Deep Fusion and multi-frame noise reduction are applied by iOS when quality is prioritized; third-party apps can't toggle them individually. Apple's Night mode isn't available to third-party apps, so Night uses maximum-quality multi-frame capture with exposure tuning.")
        }
    }

    private func name(_ k: LensStop.Kind) -> String {
        switch k {
        case .ultraWide: "ultra wide"
        case .wide: "wide"
        case .telephoto: "telephoto"
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }
}
