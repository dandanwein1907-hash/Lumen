import CoreImage
import ImageIO
import SwiftUI

struct PhotoDetailView: View {
    let itemID: UUID
    let library: CaptureLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var original: UIImage?
    @State private var enhanced: UIImage?
    @State private var showOriginal = false
    @State private var compare = false
    @State private var split: CGFloat = 0.5
    @State private var showEnhance = false
    @State private var showInfo = true
    @State private var savedMessage: String?

    private var item: CaptureItem? { library.items.first { $0.id == itemID } }

    var body: some View {
        Group {
            if let item {
                content(item)
            } else {
                Color.black.onAppear { dismiss() }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func content(_ item: CaptureItem) -> some View {
        VStack(spacing: 0) {
            imageArea(item)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showInfo {
                ScrollView {
                    VStack(spacing: 14) {
                        if let s = item.score { ScoreCard(score: s) }
                        if !item.alternates.isEmpty { AlternatesStrip(item: item, library: library) }
                        MetaRow(item: item)
                    }
                    .padding(14)
                }
                .frame(maxHeight: 260)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(item.date, format: .dateTime.month().day().hour().minute()).font(Theme.label(14, .semibold))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { withAnimation { showInfo.toggle() } } label: { Image(systemName: showInfo ? "info.circle.fill" : "info.circle") }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                ShareLink(item: library.displayURL(item)) { Image(systemName: "square.and.arrow.up") }
                Spacer()
                if item.enhancedFile != nil {
                    Button { withAnimation { compare.toggle() } } label: { Image(systemName: compare ? "rectangle.split.2x1.fill" : "rectangle.split.2x1") }
                    Spacer()
                }
                Button { showEnhance = true } label: {
                    Label("Enhance", systemImage: "wand.and.stars").labelStyle(.titleAndIcon).font(Theme.label(15, .bold))
                }
                .tint(Theme.accent)
                Spacer()
                Button {
                    Task {
                        let ok = await library.export(item)
                        savedMessage = ok ? "Saved to Photos" : "Couldn't save — check Photos permission"
                        try? await Task.sleep(for: .seconds(2)); savedMessage = nil
                    }
                } label: { Image(systemName: "square.and.arrow.down") }
                Spacer()
                Button(role: .destructive) { library.delete(item); dismiss() } label: { Image(systemName: "trash") }
            }
        }
        .overlay(alignment: .top) {
            if let savedMessage {
                Text(savedMessage).font(Theme.label(13, .semibold)).padding(.horizontal, 14).padding(.vertical, 8).glass().padding(.top, 8)
            }
        }
        .sheet(isPresented: $showEnhance) {
            EnhanceSheet(item: item, library: library).presentationDetents([.large])
        }
        .task(id: "\(item.originalFile)|\(item.enhancedFile ?? "")") { await load(item) }
    }

    @ViewBuilder
    private func imageArea(_ item: CaptureItem) -> some View {
        GeometryReader { geo in
            ZStack {
                if compare, let original, let enhanced {
                    BeforeAfterView(before: original, after: enhanced, split: $split)
                } else if let img = (showOriginal ? original : (enhanced ?? original)) {
                    Image(uiImage: img).resizable().scaledToFit()
                        .gesture(LongPressGesture(minimumDuration: 0.15).sequenced(before: DragGesture(minimumDistance: 0))
                            .onChanged { v in if case .second(true, _) = v { showOriginal = true } }
                            .onEnded { _ in showOriginal = false })
                } else {
                    ProgressView()
                }
                if enhanced != nil, !compare {
                    Text(showOriginal ? "ORIGINAL" : "ENHANCED · hold to compare")
                        .font(Theme.label(10, .heavy)).foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 4).glass()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(10)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func load(_ item: CaptureItem) async {
        let o = library.url(item, item.originalFile)
        let e = item.enhancedFile.map { library.url(item, $0) }
        let (oi, ei) = await Task.detached(priority: .userInitiated) { (loadImage(o, max: 2400), e.flatMap { loadImage($0, max: 2400) }) }.value
        original = oi
        enhanced = ei
        if ei == nil { compare = false }
    }
}

func loadImage(_ url: URL, max: CGFloat) -> UIImage? {
    let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                 kCGImageSourceThumbnailMaxPixelSize: max]
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
}

// MARK: - Before / After

struct BeforeAfterView: View {
    let before: UIImage
    let after: UIImage
    @Binding var split: CGFloat

    var body: some View {
        GeometryReader { geo in
            let size = fittedSize(after.size, in: geo.size)
            ZStack(alignment: .leading) {
                Image(uiImage: after).resizable().frame(width: size.width, height: size.height)
                Image(uiImage: before).resizable().frame(width: size.width, height: size.height)
                    .mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                Rectangle().fill(.white).frame(width: 2, height: size.height).offset(x: size.width * split - 1)
                Circle().fill(.white).frame(width: 30, height: 30)
                    .overlay(Image(systemName: "chevron.left.chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.black))
                    .offset(x: size.width * split - 15)
                Text("BEFORE").font(Theme.label(10, .heavy)).padding(6).glass().frame(maxHeight: .infinity, alignment: .top).padding(8)
                Text("AFTER").font(Theme.label(10, .heavy)).padding(6).glass()
                    .frame(width: size.width - 16, alignment: .trailing).frame(maxHeight: .infinity, alignment: .top).padding(8)
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in split = min(max(v.location.x / size.width, 0), 1) })
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }

    private func fittedSize(_ img: CGSize, in box: CGSize) -> CGSize {
        let s = min(box.width / max(img.width, 1), box.height / max(img.height, 1))
        return CGSize(width: img.width * s, height: img.height * s)
    }
}

// MARK: - Score

struct ScoreCard: View {
    let score: PhotoScore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Int(score.overall * 100))").font(.system(size: 34, weight: .bold, design: .rounded)).foregroundStyle(scoreColor(score.overall))
                VStack(alignment: .leading, spacing: 0) {
                    Text("PHOTO SCORE").font(Theme.label(9, .heavy)).foregroundStyle(.white.opacity(0.5))
                    Text(score.grade).font(Theme.label(15, .bold))
                }
                Spacer()
            }
            bar("Focus", score.focus)
            bar("Exposure", score.exposure)
            bar("Composition", score.composition)
            bar("Lighting", score.lighting)
            if let m = score.moment { bar("Moment", m) }
            if !score.notes.isEmpty {
                Text(score.notes.joined(separator: " · ")).font(Theme.label(12, .regular)).foregroundStyle(.white.opacity(0.65))
            }
        }
        .padding(14)
        .glass(16)
    }

    private func bar(_ title: String, _ v: Double) -> some View {
        HStack(spacing: 10) {
            Text(title).font(Theme.label(12, .medium)).foregroundStyle(.white.opacity(0.75)).frame(width: 92, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.1))
                    Capsule().fill(scoreColor(v)).frame(width: g.size.width * max(0.02, min(1, v)))
                }
            }
            .frame(height: 5)
            Text("\(Int(v * 100))").font(Theme.mono(11)).foregroundStyle(.white.opacity(0.7)).frame(width: 26, alignment: .trailing)
        }
    }
}

struct AlternatesStrip: View {
    let item: CaptureItem
    let library: CaptureLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Best Shot — other frames from this burst", systemImage: "square.stack").font(Theme.label(12, .semibold)).foregroundStyle(.white.opacity(0.75))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(item.alternates.enumerated()), id: \.offset) { i, file in
                        Button { library.promoteAlternate(i, of: item) } label: {
                            AsyncThumb(url: library.url(item, file))
                                .frame(width: 70, height: 70)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .bottomTrailing) {
                                    if let s = item.alternateScores[safe: i] {
                                        Text("\(Int(s * 100))").font(Theme.label(9, .heavy)).foregroundStyle(.black)
                                            .padding(.horizontal, 4).background(scoreColor(s), in: Capsule()).padding(3)
                                    }
                                }
                        }
                    }
                }
            }
            Text("Tap a frame to make it the main photo.").font(Theme.label(11)).foregroundStyle(.white.opacity(0.5))
        }
        .padding(14)
        .glass(16)
    }
}

struct AsyncThumb: View {
    let url: URL
    @State private var img: UIImage?
    var body: some View {
        Color.white.opacity(0.08)
            .overlay { if let img { Image(uiImage: img).resizable().scaledToFill() } }
            .task(id: url) { img = await Task.detached { loadImage(url, max: 220) }.value }
    }
}

struct MetaRow: View {
    let item: CaptureItem
    var body: some View {
        HStack(spacing: 14) {
            if let s = item.scene { Label(SceneType(rawValue: s)?.title ?? s, systemImage: SceneType(rawValue: s)?.symbol ?? "viewfinder") }
            if let l = item.lensLabel { Text(l) }
            if let iso = item.iso { Text("ISO \(Int(iso))") }
            if let sh = item.shutter { Text(sh) }
            if item.rawFile != nil { Text("RAW") }
        }
        .font(Theme.mono(11))
        .foregroundStyle(.white.opacity(0.6))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Enhance

struct EnhanceSheet: View {
    let item: CaptureItem
    let library: CaptureLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var options: EnhancementOptions
    @State private var preview: UIImage?
    @State private var originalPreview: UIImage?
    @State private var proxy: CIImage?
    @State private var working = false
    @State private var holdOriginal = false

    init(item: CaptureItem, library: CaptureLibrary) {
        self.item = item
        self.library = library
        _options = State(initialValue: item.enhancement ?? .defaults(for: AppSettings.shared.style))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ZStack {
                    if let img = holdOriginal ? originalPreview : (preview ?? originalPreview) {
                        Image(uiImage: img).resizable().scaledToFit()
                    } else { ProgressView() }
                }
                .frame(maxHeight: 320)
                .onLongPressGesture(minimumDuration: 0.1, pressing: { holdOriginal = $0 }, perform: {})
                Text("Hold image to see the original").font(Theme.label(11)).foregroundStyle(.white.opacity(0.5))

                Form {
                    Section("Style") {
                        Picker("Style", selection: $options.style) {
                            ForEach(PhotoStyle.allCases) { Text($0.title).tag($0) }
                        }
                        Slider(value: $options.strength, in: 0...1.5) { Text("Strength") }
                    }
                    Section("Corrections") {
                        Toggle("Lighting & dynamic range", isOn: $options.lighting)
                        Toggle("White balance", isOn: $options.whiteBalance)
                        Toggle("Noise reduction", isOn: $options.denoise)
                        Toggle("Sharpening", isOn: $options.sharpen)
                        Toggle("Straighten horizon", isOn: $options.straighten)
                        Toggle("Smart crop", isOn: $options.smartCrop)
                    }
                    Section {
                        Toggle("Reduce background distractions", isOn: $options.reduceDistractions)
                        Toggle("Portrait background blur", isOn: $options.portraitBlur)
                    } header: { Text("Subject") } footer: {
                        Text("Skin tones are protected from grading and heavy sharpening. Your original is always kept.")
                    }
                    if item.enhancedFile != nil {
                        Section { Button("Revert to original", role: .destructive) { library.revertToOriginal(item); dismiss() } }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .background(Color.black)
            .navigationTitle("Enhance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else { Button("Apply") { apply() }.bold() }
                }
            }
            .tint(Theme.accent)
        }
        .preferredColorScheme(.dark)
        .task { await loadProxy() }
        .task(id: options) { await renderPreview() }
    }

    private func loadProxy() async {
        let url = library.url(item, item.originalFile)
        let result: (CIImage?, UIImage?) = await Task.detached(priority: .userInitiated) { () -> (CIImage?, UIImage?) in
            guard let data = try? Data(contentsOf: url), let full = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return (nil, nil) }
            let s = min(1, 1400 / max(full.extent.width, full.extent.height))
            let p = full.transformed(by: .init(scaleX: s, y: s)).settingProperties(full.properties)
            return (p, EnhancementEngine.shared.thumbnail(p, maxPixel: 1400))
        }.value
        proxy = result.0
        originalPreview = result.1
        await renderPreview()
    }

    private func renderPreview() async {
        guard let proxy else { return }
        try? await Task.sleep(for: .milliseconds(120)) // debounce slider drags
        guard !Task.isCancelled else { return }
        let o = options
        let scene = item.scene.flatMap(SceneType.init(rawValue:))
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let out = EnhancementEngine.shared.enhance(proxy, matte: nil, options: o, scene: scene)
            return EnhancementEngine.shared.thumbnail(out, maxPixel: 1400)
        }.value
        if !Task.isCancelled { preview = img }
    }

    private func apply() {
        working = true
        let o = options
        let url = library.url(item, item.originalFile)
        let scene = item.scene.flatMap(SceneType.init(rawValue:))
        Task {
            let data: Data? = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let src = try? Data(contentsOf: url),
                      let out = EnhancementEngine.shared.enhance(data: src, options: o, scene: scene) else { return nil }
                return EnhancementEngine.shared.encodeHEIF(out)
            }.value
            if let data { library.setEnhanced(data, options: o, for: item) }
            working = false
            dismiss()
        }
    }
}
