import Foundation
import UIKit
import ImageIO
import Photos

/// Persistent metadata record for an image saved to the App's unified offline Downloads store.
/// Once downloaded, the image is 100% detached from Immich / OpenList servers and lives locally on device.
struct DownloadedPhoto: Identifiable, Hashable, Codable {
    var id: String
    var fileName: String
    var displayName: String
    var mime: String
    var fileSize: Int64
    var source: String // "Immich" | "网盘" | "去背 PNG" | "编辑"
    var downloadedAt: TimeInterval
    var pixelWidth: Int?
    var pixelHeight: Int?
    var revision: Int
    var uploadedToImmich: Bool? = nil

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var resolutionText: String? {
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            return "\(w) × \(h)"
        }
        return nil
    }
}

/// Unified local offline Downloads store shared across all modes (Immich, OpenList, AI Matting).
/// Files live in Documents/ImmichHubDownloads/ so iOS never purges them like Caches/,
/// and all editing (Rotate, Crop/Flip, Live Text OCR, Share, Batch Delete, Batch Export) runs 100% on-device.
@MainActor
final class LocalDownloadsManager: ObservableObject {
    static let shared = LocalDownloadsManager()

    @Published private(set) var items: [DownloadedPhoto] = []

    private let storeDir: URL
    private let indexURL: URL
    private let thumbCache = NSCache<NSString, UIImage>()
    private let fullCache = NSCache<NSString, UIImage>()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("ImmichHubDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storeDir = dir
        self.indexURL = dir.appendingPathComponent("index.json")

        thumbCache.countLimit = 240
        thumbCache.totalCostLimit = 48 * 1024 * 1024
        fullCache.countLimit = 6
        fullCache.totalCostLimit = 80 * 1024 * 1024

        loadIndex()
    }

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    func fileURL(for item: DownloadedPhoto) -> URL {
        storeDir.appendingPathComponent(item.fileName)
    }

    // MARK: - Persistence

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([DownloadedPhoto].self, from: data) else {
            items = []
            return
        }
        let fm = FileManager.default
        let valid = decoded.filter { fm.fileExists(atPath: storeDir.appendingPathComponent($0.fileName).path) }
        items = valid
        if valid.count != decoded.count {
            persistIndex()
        }
    }

    private func persistIndex() {
        let snap = items
        let url = indexURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Save New Download (From Any Mode)

    @discardableResult
    func saveDownload(data: Data, suggestedName: String, mime: String, source: String) async throws -> DownloadedPhoto {
        guard !data.isEmpty else {
            throw NSError(domain: "ImmichHubDownloads", code: 1, userInfo: [NSLocalizedDescriptionKey: "图片数据为空"])
        }
        let id = UUID().uuidString
        let detectedMime = Self.resolveMIME(data: data, fallback: mime)
        let ext = Self.fileExtension(for: suggestedName, mime: detectedMime)
        let cleanDisplay = Self.cleanDisplayName(suggestedName, fallbackExt: ext)
        let diskFileName = "\(id).\(ext)"
        let targetURL = storeDir.appendingPathComponent(diskFileName)

        let dims: (Int?, Int?) = try await Task.detached(priority: .userInitiated) {
            try data.write(to: targetURL, options: .atomic)
            return Self.readPixelDimensions(from: data)
        }.value

        let photo = DownloadedPhoto(
            id: id,
            fileName: diskFileName,
            displayName: cleanDisplay,
            mime: detectedMime,
            fileSize: Int64(data.count),
            source: source,
            downloadedAt: Date().timeIntervalSince1970,
            pixelWidth: dims.0,
            pixelHeight: dims.1,
            revision: 1
        )
        items.insert(photo, at: 0)
        persistIndex()
        return photo
    }

    // MARK: - Offline On-Device Editing (Rotate, Crop/Flip, Replace or Save As New)

    func rotatePhoto(id: String, degrees: CGFloat) async throws -> DownloadedPhoto {
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            throw NSError(domain: "ImmichHubDownloads", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到本地图片"])
        }
        var item = items[idx]
        let url = fileURL(for: item)
        let mime = item.mime

        let (outData, outMime, dims): (Data, String, (Int?, Int?)) = try await Task.detached(priority: .userInitiated) {
            let raw = try Data(contentsOf: url)
            guard let src = UIImage(data: raw) else {
                throw NSError(domain: "ImmichHubDownloads", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取图片数据"])
            }
            let rotated = src.rotatedByDegrees(degrees)
            let isPNG = mime.lowercased().contains("png") || rotated.hasAlphaTransparency()
            let encoded: Data?
            let finalMime: String
            if isPNG {
                encoded = rotated.pngData()
                finalMime = "image/png"
            } else {
                encoded = rotated.jpegData(compressionQuality: 0.95)
                finalMime = "image/jpeg"
            }
            guard let finalData = encoded, !finalData.isEmpty else {
                throw NSError(domain: "ImmichHubDownloads", code: 4, userInfo: [NSLocalizedDescriptionKey: "图片编码失败"])
            }
            try finalData.write(to: url, options: .atomic)
            return (finalData, finalMime, Self.readPixelDimensions(from: finalData))
        }.value

        invalidateCache(for: item)
        item.mime = outMime
        item.fileSize = Int64(outData.count)
        item.pixelWidth = dims.0
        item.pixelHeight = dims.1
        item.revision += 1

        if let curIdx = items.firstIndex(where: { $0.id == id }) {
            items[curIdx] = item
        }
        persistIndex()
        return item
    }

    func saveEditedPhoto(sourceItem: DownloadedPhoto, data: Data, isPNG: Bool, saveAsNew: Bool) async throws -> DownloadedPhoto {
        let outMime = isPNG ? "image/png" : "image/jpeg"
        let outExt = isPNG ? "png" : "jpg"

        if saveAsNew {
            let stem = (sourceItem.displayName as NSString).deletingPathExtension
            let newName = "\(stem.isEmpty ? "photo" : stem)_edited.\(outExt)"
            let created = try await saveDownload(data: data, suggestedName: newName, mime: outMime, source: sourceItem.source)
            // Place right next to the source item if desired, or keep at top (move right after source for smooth viewer transition)
            if let srcIdx = items.firstIndex(where: { $0.id == sourceItem.id }),
               let newIdx = items.firstIndex(where: { $0.id == created.id }) {
                let moved = items.remove(at: newIdx)
                let insertPos = min(srcIdx + 1, items.count)
                items.insert(moved, at: insertPos)
                persistIndex()
            }
            return created
        }

        // Replace existing local file (handling .jpg <-> .png extension change cleanly)
        guard let idx = items.firstIndex(where: { $0.id == sourceItem.id }) else {
            throw NSError(domain: "ImmichHubDownloads", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到本地图片"])
        }
        var updated = items[idx]
        let oldURL = fileURL(for: updated)
        let newDiskName = "\(updated.id).\(outExt)"
        let newURL = storeDir.appendingPathComponent(newDiskName)

        let dims: (Int?, Int?) = try await Task.detached(priority: .userInitiated) {
            try data.write(to: newURL, options: .atomic)
            if newURL != oldURL {
                try? FileManager.default.removeItem(at: oldURL)
            }
            return Self.readPixelDimensions(from: data)
        }.value

        invalidateCache(for: updated)
        let stem = (updated.displayName as NSString).deletingPathExtension
        updated.fileName = newDiskName
        updated.displayName = "\(stem.isEmpty ? updated.id : stem).\(outExt)"
        updated.mime = outMime
        updated.fileSize = Int64(data.count)
        updated.pixelWidth = dims.0
        updated.pixelHeight = dims.1
        updated.revision += 1

        if let curIdx = items.firstIndex(where: { $0.id == sourceItem.id }) {
            items[curIdx] = updated
        }
        persistIndex()
        return updated
    }

    // MARK: - Delete (Single & Batch)

    func deletePhotos(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let toDelete = items.filter { ids.contains($0.id) }
        for item in toDelete {
            invalidateCache(for: item)
            let url = fileURL(for: item)
            try? FileManager.default.removeItem(at: url)
        }
        items.removeAll { ids.contains($0.id) }
        persistIndex()
    }

    func containsPhoto(id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return FileManager.default.fileExists(atPath: fileURL(for: item).path)
    }

    func markUploadedToImmich(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var changed = false
        for i in items.indices {
            if ids.contains(items[i].id) && items[i].uploadedToImmich != true {
                items[i].uploadedToImmich = true
                changed = true
            }
        }
        if changed {
            persistIndex()
        }
    }

    func readPhotoData(for item: DownloadedPhoto) async throws -> (Data, String) {
        let url = fileURL(for: item)
        let fallbackMime = item.mime
        return try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else {
                throw NSError(domain: "ImmichHubDownloads", code: 11, userInfo: [NSLocalizedDescriptionKey: "本地图片文件为空"])
            }
            let mime = Self.resolveMIME(data: data, fallback: fallbackMime)
            return (data, mime)
        }.value
    }

    // MARK: - Batch Share & Batch Save to iOS Photos

    func shareURLs(for ids: Set<String>) -> [URL] {
        let ordered = items.filter { ids.contains($0.id) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ImmichHubBatchShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var usedNames = Set<String>()
        var result: [URL] = []

        for item in ordered {
            let src = fileURL(for: item)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            var name = item.displayName
            if usedNames.contains(name) {
                let stem = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                name = "\(stem)_\(item.id.prefix(6)).\(ext.isEmpty ? "jpg" : ext)"
            }
            usedNames.insert(name)
            let dst = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                result.append(dst)
            } else {
                result.append(src)
            }
        }
        return result
    }

    func saveBatchToPhotos(ids: Set<String>) async throws -> Int {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "ImmichHubDownloads", code: 10, userInfo: [NSLocalizedDescriptionKey: "未授予系统相册写入权限"])
        }
        let targets = items.filter { ids.contains($0.id) }.map { fileURL(for: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !targets.isEmpty else { return 0 }

        try await PHPhotoLibrary.shared().performChanges {
            for url in targets {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, fileURL: url, options: nil)
            }
        }
        return targets.count
    }

    // MARK: - Fast Off-Thread Local Image Decoding & Caching

    func cachedThumb(for item: DownloadedPhoto) -> UIImage? {
        thumbCache.object(forKey: "\(item.id)|\(item.revision)" as NSString)
    }

    func loadThumbnail(for item: DownloadedPhoto, maxPixelSize: Int = 560) async -> UIImage? {
        let key = "\(item.id)|\(item.revision)" as NSString
        if let hit = thumbCache.object(forKey: key) {
            return hit
        }
        let url = fileURL(for: item)
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            Self.decodeLocalImage(at: url, maxPixelSize: maxPixelSize)
        }.value
        if let img {
            let cost = max(1, Int(img.size.width * img.size.height * img.scale * img.scale * 4))
            thumbCache.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    func loadDisplayImage(for item: DownloadedPhoto, maxPixelSize: Int = 3840) async -> UIImage? {
        let key = "\(item.id)|\(item.revision)|\(maxPixelSize)" as NSString
        if let hit = fullCache.object(forKey: key) {
            return hit
        }
        let url = fileURL(for: item)
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            Self.decodeLocalImage(at: url, maxPixelSize: maxPixelSize)
        }.value
        if let img {
            let cost = max(1, Int(img.size.width * img.size.height * img.scale * img.scale * 4))
            fullCache.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    func loadLosslessUIImage(for item: DownloadedPhoto) async -> UIImage? {
        let url = fileURL(for: item)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return UIImage(data: data)
        }.value
    }

    private func invalidateCache(for item: DownloadedPhoto) {
        thumbCache.removeObject(forKey: "\(item.id)|\(item.revision)" as NSString)
        fullCache.removeObject(forKey: "\(item.id)|\(item.revision)|3840" as NSString)
        fullCache.removeObject(forKey: "\(item.id)|\(item.revision)|0" as NSString)
    }

    // MARK: - Nonisolated File Helpers

    private nonisolated static func decodeLocalImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if maxPixelSize > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
                return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
            }
        }
        guard let data = try? Data(contentsOf: url), let raw = UIImage(data: data) else { return nil }
        return raw.preparingForDisplay() ?? raw
    }

    private nonisolated static func readPixelDimensions(from data: Data) -> (Int?, Int?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (nil, nil)
        }
        var w = props[kCGImagePropertyPixelWidth] as? Int
        var h = props[kCGImagePropertyPixelHeight] as? Int
        if let orient = props[kCGImagePropertyOrientation] as? Int, [5, 6, 7, 8].contains(orient) {
            swap(&w, &h)
        }
        return (w, h)
    }

    private nonisolated static func resolveMIME(data: Data, fallback: String) -> String {
        if data.count >= 12 {
            let b = [UInt8](data.prefix(12))
            if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "image/png" }
            if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return "image/jpeg" }
            if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "image/gif" }
            if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
               b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return "image/webp" }
        }
        return fallback.isEmpty ? "image/jpeg" : fallback
    }

    private nonisolated static func fileExtension(for name: String, mime: String) -> String {
        let m = mime.lowercased()
        if m.contains("png") { return "png" }
        if m.contains("webp") { return "webp" }
        if m.contains("gif") { return "gif" }
        if m.contains("heic") || m.contains("heif") { return "heic" }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty && ext.count <= 5 { return ext }
        return "jpg"
    }

    private nonisolated static func cleanDisplayName(_ suggested: String, fallbackExt: String) -> String {
        let base = (suggested as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return "photo.\(fallbackExt)"
        }
        if (base as NSString).pathExtension.isEmpty {
            return "\(base).\(fallbackExt)"
        }
        return base
    }
}
