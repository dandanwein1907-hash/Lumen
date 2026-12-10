import SwiftUI

// MARK: - Shutter

struct ShutterButton: View {
    let isVideo: Bool
    let isRecording: Bool
    let isBusy: Bool
    let directorProgress: Double
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4).frame(width: 78, height: 78)
                if directorProgress > 0 {
                    Circle()
                        .trim(from: 0, to: directorProgress)
                        .stroke(Theme.ai, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 78, height: 78)
                }
                Group {
                    if isVideo {
                        RoundedRectangle(cornerRadius: isRecording ? 6 : 32, style: .continuous)
                            .fill(Color.red)
                            .frame(width: isRecording ? 30 : 64, height: isRecording ? 30 : 64)
                    } else {
                        Circle().fill(.white).frame(width: 64, height: 64)
                            .opacity(isBusy ? 0.6 : 1)
                    }
                }
                .scaleEffect(pressed ? 0.9 : 1)
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isRecording)
        }
        .buttonStyle(PressStyle(pressed: $pressed))
        .accessibilityLabel(isVideo ? (isRecording ? "Stop recording" : "Record video") : "Take photo")
    }
}

struct PressStyle: ButtonStyle {
    @Binding var pressed: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, v in withAnimation(.easeOut(duration: 0.1)) { pressed = v } }
    }
}

// MARK: - Zoom

struct ZoomControl: View {
    let lenses: [LensStop]
    let displayZoom: CGFloat
    let activeLens: LensStop.Kind
    let suggested: LensStop?
    let onSelect: (LensStop) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(lenses) { lens in
                let isCurrent = current?.id == lens.id
                Button { onSelect(lens) } label: {
                    Text(isCurrent ? label(for: displayZoom) : lens.label)
                        .font(Theme.label(isCurrent ? 12 : 11, .bold))
                        .monospacedDigit()
                        .foregroundStyle(isCurrent ? Theme.accent : .white)
                        .frame(width: isCurrent ? 40 : 32, height: isCurrent ? 40 : 32)
                        .background(Circle().fill(.black.opacity(0.45)))
                        .overlay(Circle().strokeBorder(suggested?.id == lens.id ? Theme.aiColor : .clear, lineWidth: 1.5))
                }
                .accessibilityLabel("\(lens.label) times, \(lens.kind.rawValue) lens")
            }
        }
        .padding(5)
        .background(Capsule().fill(.black.opacity(0.25)))
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: current?.id)
    }

    private var current: LensStop? {
        lenses.last { $0.displayFactor <= displayZoom + 0.05 } ?? lenses.first
    }

    private func label(for z: CGFloat) -> String {
        if z < 1 { return String(format: ".%d×", Int((z * 10).rounded())) }
        let rounded = (z * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))×" : String(format: "%.1f×", rounded)
    }
}

// MARK: - Mode selector

struct ModeSelector: View {
    let selected: ShootingMode
    let onSelect: (ShootingMode) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(ShootingMode.allCases) { m in
                        Button { onSelect(m) } label: {
                            Text(m.title)
                                .font(Theme.label(13, selected == m ? .bold : .medium))
                                .tracking(0.6)
                                .foregroundStyle(selected == m ? Theme.accent : .white.opacity(0.75))
                        }
                        .id(m)
                    }
                }
                .padding(.horizontal, 180)
            }
            .onAppear { proxy.scrollTo(selected, anchor: .center) }
            .onChange(of: selected) { _, m in withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { proxy.scrollTo(m, anchor: .center) } }
        }
        .frame(height: 30)
        .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
    }
}

// MARK: - AI status

struct AIStatusPill: View {
    let text: String
    let scene: SceneType
    let directorOn: Bool
    let hdr: Bool
    let macro: Bool
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Theme.ai)
                .frame(width: 7, height: 7)
                .scaleEffect(pulse ? 1.25 : 0.85)
                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            Image(systemName: scene.symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            Text(text)
                .font(Theme.label(12, .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .contentTransition(.opacity)
            if hdr { Tag("HDR") }
            if macro { Tag("MACRO") }
            if directorOn { Tag("DIRECTOR", ai: true) }
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .glass()
        .animation(.easeInOut(duration: 0.25), value: text)
        .onAppear { pulse = true }
        .accessibilityElement(children: .combine)
    }
}

struct Tag: View {
    let text: String
    var ai = false
    init(_ text: String, ai: Bool = false) { self.text = text; self.ai = ai }
    var body: some View {
        Text(text)
            .font(Theme.label(9, .heavy))
            .foregroundStyle(.black)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(ai ? AnyShapeStyle(Theme.ai) : AnyShapeStyle(Theme.accent), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Guidance

struct GuidanceBanner: View {
    let guidance: Guidance

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 13, weight: .bold))
                .foregroundStyle(guidance.kind == .ready ? Theme.good : Theme.accent)
            Text(guidance.text)
                .font(Theme.label(14, .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .glass()
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
        .id(guidance.id)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var icon: String {
        switch guidance.direction {
        case .left?: return "arrow.left"
        case .right?: return "arrow.right"
        case .up?: return "arrow.up"
        case .down?: return "arrow.down"
        case .back?: return "arrow.down.right.and.arrow.up.left"
        case .forward?: return "arrow.up.left.and.arrow.down.right"
        case .rotateLeft?: return "rotate.left"
        case .rotateRight?: return "rotate.right"
        case nil:
            switch guidance.kind {
            case .ready: return "checkmark.circle.fill"
            case .light: return "sun.max"
            case .focus: return "hand.raised"
            default: return "sparkles"
            }
        }
    }
}

struct SuggestionChip: View {
    let icon: String
    let text: String
    let actionTitle: String
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Theme.ai).font(.system(size: 12, weight: .bold))
            Text(text).font(Theme.label(12, .medium)).foregroundStyle(.white).lineLimit(2)
            Button(actionTitle, action: onAccept)
                .font(Theme.label(12, .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.accent, in: Capsule())
            Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.6)) }
                .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 12).padding(.trailing, 10).padding(.vertical, 6)
        .glass()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

struct IdeaCard: View {
    let idea: CreativeAdvisor.Idea
    let onApply: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: idea.symbol).font(.system(size: 15)).foregroundStyle(Theme.ai).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text("IDEA").font(Theme.label(9, .heavy)).foregroundStyle(.white.opacity(0.5)).tracking(1)
                Text(idea.text).font(Theme.label(12, .medium)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                if let onApply {
                    Button("Try it", action: onApply).font(Theme.label(12, .bold)).foregroundStyle(Theme.accent)
                }
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.5)) }
        }
        .padding(12)
        .frame(maxWidth: 320)
        .glass(16)
        .transition(.move(edge: .leading).combined(with: .opacity))
    }
}

// MARK: - Director

struct DirectorPanel: View {
    let director: AIDirector
    let autoCapture: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(AIDirector.Step.allCases, id: \.self) { step in
                    let done = director.completed.contains(step)
                    VStack(spacing: 3) {
                        Capsule().fill(done ? AnyShapeStyle(Theme.ai) : AnyShapeStyle(.white.opacity(0.2))).frame(height: 3)
                        Text(step.title).font(Theme.label(8, .semibold)).foregroundStyle(done ? .white : .white.opacity(0.45))
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.ai)
                Text(director.headline).font(Theme.label(12, .medium)).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 0)
                Text(autoCapture ? "AUTO-CAPTURE ON" : "MANUAL CAPTURE")
                    .font(Theme.label(8, .heavy)).foregroundStyle(autoCapture ? Theme.accent : .white.opacity(0.5))
            }
        }
        .padding(10)
        .frame(maxWidth: 340)
        .glass(14)
        .animation(.easeInOut(duration: 0.25), value: director.completed)
    }

    private var icon: String {
        switch director.phase {
        case .analyzing: "eye"
        case .optimizing: "camera.aperture"
        case .guiding: "scope"
        case .ready: "checkmark.circle"
        case .countdown: "timer"
        case .cooldown: "checkmark"
        case .off: "sparkles"
        }
    }
}

// MARK: - Round icon button

struct IconButton: View {
    let symbol: String
    var tint: Color = .white
    var size: CGFloat = 38
    var rotation: Angle = .zero
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(.black.opacity(0.35)))
                .rotationEffect(rotation)
                .animation(.spring(response: 0.4, dampingFraction: 0.75), value: rotation)
        }
    }
}
