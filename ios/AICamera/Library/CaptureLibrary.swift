import AVFoundation
import CoreImage
import ImageIO
import Foundation
import Observation
import Photos
import UIKit

struct CaptureItem: Identifiable, Codable, Hashable {
    enum Kind: String, Codable { case photo, video }

    let id: UUID
    var date: Date
    var kind: Kind
    var originalFile: String
    var enhancedFile: String?
    var rawFile: String?
    /// Other frames from a Best Shot burst (user can promote one).
    var alternates: [String] = []
    var alternateScores: [Double] = []
    var score: PhotoScore?
    var scene: String?
    var mode: String
    var lensLabel: String?
    var iso: Float?
    var shutter: String?
    var enhancement: EnhancementOptions?
    var savedToPhotos = false

    static func == (a: CaptureItem, b: CaptureItem) -> Bool { a.id == b.id && a.enhancedFile == b.enhancedFile && a.originalFile == b.originalFile }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Local, private capture store. Originals are never modified; enhancements are separate files.
@MainActor
@Observable
final class CaptureLibrary {
    static let shared = CaptureLibrary()

    private(set) var items: [CaptureItem] = []
    private(set) var latestThumbnail: UIImage?

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let thumbs = NSCache<NSString, UIImage>()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        load()
        if let first = items.first { Task { latestThumbnail = await thumbnail(for: first, size: 120) } }
    }

    func url(_ item: CaptureItem, _ file: String) -> URL { root.appendingPathComponent(item.id.uuidString).appendingPathComponent(file) }
    func displayURL(_ item: CaptureItem, preferEnhanced: Bool = true) -> URL {
        url(item, preferEnhanced ? (item.enhancedFile ?? item.originalFile) : item.originalFile)
    }

    // MARK: Adding

    func addPhoto(original: Data, raw: Data?, alternates: [(Data, Double)], score: PhotoScore?, scene: SceneType?,
                  mode: ShootingMode, telemetry: ExposureTelemetry, saveToPhotos: Bool) -> CaptureItem {
        let id = UUID()
        let dir = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = Self.isHEIF(original) ? "heic" : "jpg"
        try? original.write(to: dir.appendingPathComponent("original.\(ext)"))
        var item = CaptureItem(id: id, date: Date(), kind: .photo, originalFile: "original.\(ext)", mode: mode.rawValue)
        if let raw { try? raw.write(to: dir.appendingPathComponent("original.dng")); item.rawFile = "original.dng" }
        for (i, alt) in alternates.enumerated() {
            let name = "alt\(i).\(Self.isHEIF(alt.0) ? "heic" : "jpg")"
            try? alt.0.write(to: dir.appendingPathComponent(name))
            item.alternates.append(name)
            item.alternateScores.append(alt.1)
        }
        item.score = score
        item.scene = scene?.rawValue
        item.lensLabel = String(format: "%.1f×", telemetry.displayZoom)
        item.iso = telemetry.iso
        item.shutter = telemetry.shutterLabel
        items.insert(item, at: 0)
        persist()
        Task { latestThumbnail = await thumbnail(for: item, size: 120) }
        if saveToPhotos { Task.detached { await Self.saveToPhotos(photo: original, raw: raw) } }
        return item
    }

    func addVideo(url tmp: URL, mode: ShootingMode, saveToPhotos: Bool) {
        let id = UUID()
        let dir = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("video.mov")
        try? FileManager.default.moveItem(at: tmp, to: dest)
        let item = CaptureItem(id: id, date: Date(), kind: .video, originalFile: "video.mov", mode: mode.rawValue)
        items.insert(item, at: 0)
        persist()
        Task { latestThumbnail = await thumbnail(for: item, size: 120) }
        if saveToPhotos { Task.detached { await Self.saveVideoToPhotos(dest) } }
    }

    func setEnhanced(_ data: Data, options: EnhancementOptions, for item: CaptureItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        let name = "enhanced-\(Int(Date().timeIntervalSince1970)).heic"
        if let old = items[idx].enhancedFile { try? FileManager.default.removeItem(at: url(items[idx], old)) }
        try? data.write(to: url(items[idx], name))
        items[idx].enhancedFile = name
        items[idx].enhancement = options
        thumbs.removeAllObjects()
        persist()
        if idx == 0 { Task { latestThumbnail = await thumbnail(for: items[0], size: 120) } }
    }

    func revertToOriginal(_ item: CaptureItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }), let f = items[idx].enhancedFile else { return }
        try? FileManager.default.removeItem(at: url(items[idx], f))
        items[idx].enhancedFile = nil
        items[idx].enhancement = nil
        thumbs.removeAllObjects()
        persist()
    }

    /// Best Shot: promote an alternate frame to be the main photo (the previous main becomes an alternate).
    func promoteAlternate(_ index: Int, of item: CaptureItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }), index < items[idx].alternates.count else { return }
        var it = items[idx]
        let alt = it.alternates[index]
        let altScore = it.alternateScores[safe: index] ?? 0
        it.alternates[index] = it.originalFile
        it.alternateScores[index] = it.score?.overall ?? 0
        it.originalFile = alt
        if let f = it.enhancedFile { try? FileManager.default.removeItem(at: url(it, f)); it.enhancedFile = nil }
        if let data = try? Data(contentsOf: url(it, alt)) { it.score = PhotoScorer.score(data: data) } else { it.score?.overall = altScore }
        items[idx] = it
        thumbs.removeAllObjects()
        persist()
    }

    func delete(_ item: CaptureItem) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(item.id.uuidString))
        items.removeAll { $0.id == item.id }
        persist()
        latestThumbnail = nil
        if let f = items.first { Task { latestThumbnail = await thumbnail(for: f, size: 120) } }
    }

    func export(_ item: CaptureItem) async -> Bool {
        let data = try? Data(contentsOf: displayURL(item))
        if item.kind == .video { return await Self.saveVideoToPhotos(url(item, item.originalFile)) }
        guard let data else { return false }
        return await Self.saveToPhotos(photo: data, raw: nil)
    }

    // MARK: Thumbnails

    func thumbnail(for item: CaptureItem, size: CGFloat, preferEnhanced: Bool = true) async -> UIImage? {
        let key = "\(item.id)-\(Int(size))-\(preferEnhanced)-\(item.enhancedFile ?? "")-\(item.originalFile)" as NSString
        if let t = thumbs.object(forKey: key) { return t }
        let fileURL = item.kind == .video ? url(item, item.originalFile) : displayURL(item, preferEnhanced: preferEnhanced)
        let isVideo = item.kind == .video
        let img: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            if isVideo {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: size * 3, height: size * 3)
                guard let cg = try? await gen.image(at: .zero).image else { return nil }
                return UIImage(cgImage: cg)
            }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: size * 3]
            guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
        if let img { thumbs.setObject(img, forKey: key) }
        return img
    }

    // MARK: Persistence

    private var indexURL: URL { root.appendingPathComponent("index.json") }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([CaptureItem].self, from: data) else { return }
        items = decoded.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.id.uuidString).path) }
    }

    private func persist() {
        let snapshot = items
        let url = indexURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }

    // MARK: Photos (add-only permission)

    @discardableResult
    nonisolated static func saveToPhotos(photo: Data, raw: Data?) async -> Bool {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: photo, options: nil)
                if let raw { req.addResource(with: .alternatePhoto, data: raw, options: nil) }
            }
            return true
        } catch { return false }
    }

    @discardableResult
    nonisolated static func saveVideoToPhotos(_ url: URL) async -> Bool {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }
            return true
        } catch { return false }
    }

    nonisolated static func isHEIF(_ data: Data) -> Bool {
        guard data.count > 12 else { return false }
        let brand = String(data: data[4..<12], encoding: .ascii) ?? ""
        return brand.hasPrefix("ftyphei") || brand.hasPrefix("ftypmif") || brand.hasPrefix("ftyphev")
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
