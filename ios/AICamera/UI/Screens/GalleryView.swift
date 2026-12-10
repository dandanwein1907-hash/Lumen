import AVKit
import SwiftUI

struct GalleryView: View {
    let library: CaptureLibrary
    var initial: CaptureItem?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [CaptureItem] = []

    private let columns = [GridItem(.adaptive(minimum: 110), spacing: 2)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if library.items.isEmpty {
                    ContentUnavailableView("No captures yet", systemImage: "camera", description: Text("Photos you take appear here. Originals are always kept."))
                        .padding(.top, 120)
                }
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(library.items) { item in
                        NavigationLink(value: item) { GalleryCell(item: item, library: library) }
                    }
                }
            }
            .background(Color.black)
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: CaptureItem.self) { item in
                if item.kind == .video { VideoDetailView(item: item, library: library) } else { PhotoDetailView(itemID: item.id, library: library) }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { if let initial, library.items.contains(initial) { path = [initial] } }
    }
}

struct GalleryCell: View {
    let item: CaptureItem
    let library: CaptureLibrary
    @State private var image: UIImage?

    var body: some View {
        Color.white.opacity(0.06)
            .aspectRatio(1, contentMode: .fill)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    if item.kind == .video { Image(systemName: "video.fill") }
                    if item.enhancedFile != nil { Image(systemName: "wand.and.stars") }
                    if !item.alternates.isEmpty { Image(systemName: "square.stack") }
                }
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.white).padding(5).shadow(radius: 2)
            }
            .overlay(alignment: .bottomTrailing) {
                if let s = item.score {
                    Text("\(Int(s.overall * 100))").font(Theme.label(10, .heavy)).foregroundStyle(.black)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(scoreColor(s.overall), in: Capsule()).padding(5)
                }
            }
            .task(id: item.enhancedFile ?? item.originalFile) { image = await library.thumbnail(for: item, size: 130) }
    }
}

func scoreColor(_ v: Double) -> Color {
    v >= 0.78 ? Theme.good : v >= 0.6 ? Theme.accent : .orange
}

struct VideoDetailView: View {
    let item: CaptureItem
    let library: CaptureLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        VStack {
            if let player { VideoPlayer(player: player) }
        }
        .background(Color.black)
        .onAppear { player = AVPlayer(url: library.url(item, item.originalFile)); player?.play() }
        .onDisappear { player?.pause() }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                ShareLink(item: library.url(item, item.originalFile)) { Image(systemName: "square.and.arrow.up") }
                Spacer()
                Button(role: .destructive) { library.delete(item); dismiss() } label: { Image(systemName: "trash") }
            }
        }
    }
}
