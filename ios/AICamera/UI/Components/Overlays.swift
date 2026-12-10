import SwiftUI

// MARK: - Theme

enum Theme {
    static let accent = Color(red: 1.0, green: 0.84, blue: 0.04)
    static let ai = LinearGradient(colors: [Color(red: 0.45, green: 0.85, blue: 1.0), Color(red: 0.70, green: 0.55, blue: 1.0)],
                                   startPoint: .leading, endPoint: .trailing)
    static let aiColor = Color(red: 0.55, green: 0.75, blue: 1.0)
    static let good = Color(red: 0.35, green: 0.9, blue: 0.55)
    static func label(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font { .system(size: size, weight: weight, design: .rounded) }
    static func mono(_ size: CGFloat) -> Font { .system(size: size, weight: .medium, design: .monospaced) }
}

struct Glass: ViewModifier {
    var cornerRadius: CGFloat = 100
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial.opacity(0.9), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
    }
}

extension View {
    func glass(_ radius: CGFloat = 100) -> some View { modifier(Glass(cornerRadius: radius)) }
}

extension MotionMonitor {
    /// Rotation for icons so they stay upright while the UI is portrait-locked.
    var iconRotation: Angle {
        switch orientation {
        case .landscapeLeft: .degrees(90)
        case .landscapeRight: .degrees(-90)
        case .portraitUpsideDown: .degrees(180)
        default: .zero
        }
    }
}

// MARK: - Composition overlay

/// Draws thirds grid, level, detected subjects and the coach's target, all in the camera
/// image's coordinate space (aspect-fill aware) so they line up with the preview exactly.
struct CompositionOverlay: View {
    let analysis: SceneAnalysis
    let composition: CompositionResult
    let showGrid: Bool
    let showLevel: Bool
    let showSubjects: Bool
    let levelAngle: Double
    let orientation: MotionMonitor.Orientation

    var body: some View {
        GeometryReader { geo in
            let r = CameraController.imageRect(in: geo.size, aspect: analysis.bufferAspect)
            ZStack {
                if showGrid { grid(r) }
                if showSubjects { subjects(r) }
                target(r)
                if let vp = analysis.vanishingPoint, analysis.primary == nil {
                    Circle().strokeBorder(Theme.aiColor.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .frame(width: 22, height: 22)
                        .position(x: r.minX + vp.x * r.width, y: r.minY + vp.y * r.height)
                }
                if showLevel { level(geo.size) }
            }
            .animation(.easeOut(duration: 0.18), value: analysis.primary?.rect)
        }
        .allowsHitTesting(false)
    }

    private func grid(_ r: CGRect) -> some View {
        Path { p in
            for i in 1...2 {
                let x = r.minX + r.width * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                let y = r.minY + r.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
            }
        }
        .stroke(.white.opacity(0.22), lineWidth: 0.5)
    }

    private func subjects(_ r: CGRect) -> some View {
        ForEach(analysis.subjects.filter { $0.kind != .person || analysis.faces.isEmpty }) { s in
            let rect = CGRect(x: r.minX + s.rect.minX * r.width, y: r.minY + s.rect.minY * r.height,
                              width: s.rect.width * r.width, height: s.rect.height * r.height)
            let color: Color = s.isAnimal ? Theme.good : (s.eyesOpen == false ? .orange : Theme.accent)
            CornerBrackets()
                .stroke(color.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            if s.isAnimal || s.kind == .person {
                Text(s.label)
                    .font(Theme.label(10))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(color, in: Capsule())
                    .position(x: rect.midX, y: max(12, rect.minY - 10))
            }
        }
    }

    @ViewBuilder
    private func target(_ r: CGRect) -> some View {
        if let t = composition.targetPoint, let c = composition.subjectCenter, hypot(t.x - c.x, t.y - c.y) > 0.06 {
            let tp = CGPoint(x: r.minX + t.x * r.width, y: r.minY + t.y * r.height)
            let cp = CGPoint(x: r.minX + c.x * r.width, y: r.minY + c.y * r.height)
            Path { p in p.move(to: cp); p.addLine(to: tp) }
                .stroke(.white.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            Circle()
                .strokeBorder(.white.opacity(0.8), lineWidth: 1.5)
                .frame(width: 26, height: 26)
                .overlay(Circle().fill(.white.opacity(0.8)).frame(width: 4, height: 4))
                .position(tp)
        }
    }

    private func level(_ size: CGSize) -> some View {
        let angle = levelAngle
        let isLevel = abs(angle) < 1
        let visible = orientation != .faceUp && orientation != .faceDown && abs(angle) < 20
        return ZStack {
            Capsule().fill(.white.opacity(0.5)).frame(width: 30, height: 1.5).offset(x: -55)
            Capsule().fill(.white.opacity(0.5)).frame(width: 30, height: 1.5).offset(x: 55)
            Capsule().fill(isLevel ? Theme.accent : .white.opacity(0.9)).frame(width: 70, height: isLevel ? 2 : 1.5)
                .rotationEffect(.degrees(isLevel ? 0 : angle))
        }
        .opacity(visible ? 1 : 0)
        .position(x: size.width / 2, y: size.height / 2)
        .animation(.easeOut(duration: 0.15), value: isLevel)
    }
}

struct CornerBrackets: Shape {
    func path(in r: CGRect) -> Path {
        let l = min(r.width, r.height) * 0.22
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY + l)); p.addLine(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX + l, y: r.minY))
        p.move(to: CGPoint(x: r.maxX - l, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY + l))
        p.move(to: CGPoint(x: r.maxX, y: r.maxY - l)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX - l, y: r.maxY))
        p.move(to: CGPoint(x: r.minX + l, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY - l))
        return p
    }
}

/// Focus/exposure square that appears where the user tapped.
struct FocusSquare: View {
    let locked: Bool
    @State private var scale: CGFloat = 1.5
    @State private var opacity: Double = 1

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Theme.accent, lineWidth: 1.2)
            .frame(width: 76, height: 76)
            .overlay(alignment: .top) {
                if locked {
                    Text("AE/AF LOCK").font(Theme.label(10, .bold)).foregroundStyle(.black)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.accent, in: Capsule()).offset(y: -22)
                }
            }
            .scaleEffect(scale)
            .opacity(opacity)
            .onAppear {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { scale = 1 }
                if !locked { withAnimation(.easeOut(duration: 0.6).delay(1.4)) { opacity = 0.0 } }
            }
            .allowsHitTesting(false)
    }
}
