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

struct DownloadedTrashItem: Identifiable, Hashable, Codable {
    var photo: DownloadedPhoto
    var deletedAt: TimeInterval
    var expireAt: TimeInterval

    var id: String { photo.id }

    func remainingSeconds(at now: TimeInterval = Date().timeIntervalSince1970) -> Int {
        max(0, Int(ceil(expireAt - now)))
    }

    func remainingBadge(at now: TimeInterval = Date().timeIntervalSince1970) -> String {
        let sec = remainingSeconds(at: now)
        if sec <= 0 { return "即将删除" }
        if sec < 60 { return "\(sec)秒后删" }
        if sec < 3600 { return "\((sec + 59) / 60)分后删" }
        let hrs = sec / 3600
        let mins = (sec % 3600 + 59) / 60
        if mins == 0 || mins == 60 { return "\(hrs + (mins == 60 ? 1 : 0))小时后删" }
        return "\(hrs)时\(mins)分后删"
    }
}

/// Unified local offline Downloads store shared across all modes (Immich, OpenList, AI Matting).
/// Files live in Documents/ImmichHubDownloads/ so iOS never purges them like Caches/,
/// and all editing (Rotate, Crop/Flip, Live Text OCR, Share, Batch Delete, Batch Export) runs 100% on-device.
@MainActor
final class LocalDownloadsManager: ObservableObject {
    static let shared = LocalDownloadsManager()

    static let defaultTrashTTLMinutes = 15
    private static let trashTTLKey = "dlTrashTTLMinutes"

    @Published private(set) var items: [DownloadedPhoto] = []
    @Published private(set) var trashItems: [DownloadedTrashItem] = []
    @Published private(set) var trashTTLMinutes: Int = LocalDownloadsManager.defaultTrashTTLMinutes

    private let storeDir: URL
    private let indexURL: URL
    private let trashIndexURL: URL
    private let thumbCache = NSCache<NSString, UIImage>()
    private let fullCache = NSCache<NSString, UIImage>()
    private var reaperTask: Task<Void, Never>?

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("ImmichHubDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storeDir = dir
        self.indexURL = dir.appendingPathComponent("index.json")
        self.trashIndexURL = dir.appendingPathComponent("trash_index.json")

        let savedTTL = UserDefaults.standard.integer(forKey: Self.trashTTLKey)
        if savedTTL >= 1 {
            self.trashTTLMinutes = savedTTL
        }

        thumbCache.countLimit = 240
        thumbCache.totalCostLimit = 48 * 1024 * 1024
        fullCache.countLimit = 10
        fullCache.totalCostLimit = 160 * 1024 * 1024

        loadIndex()
        loadTrashIndex()
        purgeExpiredTrash()
    }

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    var availableSources: [(source: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in items {
            let key = item.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = key.isEmpty ? "其他" : key
            counts[normalized, default: 0] += 1
        }
        let preferredOrder = ["网盘收藏", "网盘", "Immich", "去背 PNG", "编辑"]
        return counts.map { (source: $0.key, count: $0.value) }.sorted { a, b in
            let ia = preferredOrder.firstIndex(of: a.source)
            let ib = preferredOrder.firstIndex(of: b.source)
            switch (ia, ib) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                if a.count != b.count { return a.count > b.count }
                return a.source.localizedStandardCompare(b.source) == .orderedAscending
            }
        }
    }

    func items(filteredBy source: String?) -> [DownloadedPhoto] {
        guard let src = source, !src.isEmpty else { return items }
        return items.filter {
            let key = $0.source.trimmingCharacters(in: .whitespacesAndNewlines)
            return (key.isEmpty ? "其他" : key) == src
        }
    }

    func formattedSize(for list: [DownloadedPhoto]) -> String {
        let sum = list.reduce(Int64(0)) { $0 + $1.fileSize }
        return ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }

    func setTrashTTL(minutes: Int) {
        let clamped = max(1, minutes)
        trashTTLMinutes = clamped
        UserDefaults.standard.set(clamped, forKey: Self.trashTTLKey)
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

    private func loadTrashIndex() {
        guard let data = try? Data(contentsOf: trashIndexURL),
              let decoded = try? JSONDecoder().decode([DownloadedTrashItem].self, from: data) else {
            trashItems = []
            return
        }
        let fm = FileManager.default
        let valid = decoded.filter { fm.fileExists(atPath: storeDir.appendingPathComponent($0.photo.fileName).path) }
        trashItems = valid
        if valid.count != decoded.count {
            persistTrashIndex()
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

    private func persistTrashIndex() {
        let snap = trashItems
        let url = trashIndexURL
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

    // MARK: - Delete & Local Virtual Recycle Bin (Zero-Alert Soft Delete + Countdown Auto-Purge)

    /// Moves local photos to the Downloads Recycle Bin immediately (zero disk copy, zero alert),
    /// scheduling automatic permanent deletion after `trashTTLMinutes`.
    @discardableResult
    func softDeletePhotos(ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let matched = items.filter { ids.contains($0.id) }
        guard !matched.isEmpty else { return 0 }

        let now = Date().timeIntervalSince1970
        let expireAt = now + TimeInterval(max(1, trashTTLMinutes) * 60)
        let wrapped = matched.map { DownloadedTrashItem(photo: $0, deletedAt: now, expireAt: expireAt) }

        items.removeAll { ids.contains($0.id) }
        trashItems.removeAll { ids.contains($0.id) }
        trashItems.insert(contentsOf: wrapped, at: 0)
        persistIndex()
        persistTrashIndex()
        armTrashReaper()
        return matched.count
    }

    /// Restores trashed photos back to the front of the Downloads list immediately.
    @discardableResult
    func restoreTrash(ids: Set<String>) -> [DownloadedPhoto] {
        guard !ids.isEmpty else { return [] }
        let matched = trashItems.filter { ids.contains($0.id) }
        guard !matched.isEmpty else { return [] }

        let restoredPhotos = matched.map { $0.photo }
        let restoredSet = Set(restoredPhotos.map { $0.id })
        trashItems.removeAll { restoredSet.contains($0.id) }
        items.removeAll { restoredSet.contains($0.id) }
        items.insert(contentsOf: restoredPhotos, at: 0)
        persistIndex()
        persistTrashIndex()
        armTrashReaper()
        return restoredPhotos
    }

    /// Permanently removes matching photos from the Downloads Recycle Bin & deletes their files on disk.
    @discardableResult
    func permanentlyDeleteTrash(ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let targets = trashItems.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return 0 }
        for t in targets {
            invalidateCache(for: t.photo)
            try? FileManager.default.removeItem(at: fileURL(for: t.photo))
        }
        trashItems.removeAll { ids.contains($0.id) }
        persistTrashIndex()
        armTrashReaper()
        return targets.count
    }

    /// Empties the entire Downloads Recycle Bin immediately.
    @discardableResult
    func emptyTrash() -> Int {
        let count = trashItems.count
        guard count > 0 else { return 0 }
        for t in trashItems {
            invalidateCache(for: t.photo)
            try? FileManager.default.removeItem(at: fileURL(for: t.photo))
        }
        trashItems.removeAll()
        persistTrashIndex()
        armTrashReaper()
        return count
    }

    /// Permanently removes all expired items in the Downloads Recycle Bin and arms the next wakeup timer.
    @discardableResult
    func purgeExpiredTrash() -> Int {
        let now = Date().timeIntervalSince1970
        let expired = trashItems.filter { $0.expireAt <= now }
        if !expired.isEmpty {
            let expIds = Set(expired.map { $0.id })
            for t in expired {
                invalidateCache(for: t.photo)
                try? FileManager.default.removeItem(at: fileURL(for: t.photo))
            }
            trashItems.removeAll { expIds.contains($0.id) }
            persistTrashIndex()
        }
        armTrashReaper()
        return expired.count
    }

    private func armTrashReaper() {
        reaperTask?.cancel()
        reaperTask = nil
        guard let earliest = trashItems.map({ $0.expireAt }).min() else { return }
        let delay = max(0.5, earliest - Date().timeIntervalSince1970)
        let capped = min(delay, 3600.0)
        reaperTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(capped * 1_000_000_000))
            if Task.isCancelled { return }
            await MainActor.run {
                self?.purgeExpiredTrash()
            }
        }
    }

    /// Direct permanent deletion from active Downloads (used e.g. when user opts to auto-clean local copies after Immich upload).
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
        let allPool = items + trashItems.map { $0.photo }
        let targets = allPool.filter { ids.contains($0.id) }.map { fileURL(for: $0) }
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

    func cachedDisplayImage(for item: DownloadedPhoto, maxPixelSize: Int = 2560) -> UIImage? {
        fullCache.object(forKey: "\(item.id)|\(item.revision)|\(maxPixelSize)" as NSString)
    }

    func loadDisplayImage(for item: DownloadedPhoto, maxPixelSize: Int = 2560) async -> UIImage? {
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

    /// Pre-decodes adjacent local photos off-thread into RAM so swiping/deleting 15-20MB downloaded originals is 0ms instant!
    func prefetchDisplayImages(for neighbors: [DownloadedPhoto], maxPixelSize: Int = 2560) {
        for item in neighbors {
            let key = "\(item.id)|\(item.revision)|\(maxPixelSize)" as NSString
            if fullCache.object(forKey: key) != nil { continue }
            let url = fileURL(for: item)
            Task.detached(priority: .utility) { [weak self] in
                guard let img = Self.decodeLocalImage(at: url, maxPixelSize: maxPixelSize) else { return }
                let cost = max(1, Int(img.size.width * img.size.height * img.scale * img.scale * 4))
                await MainActor.run {
                    self?.fullCache.setObject(img, forKey: key, cost: cost)
                }
            }
        }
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
        fullCache.removeObject(forKey: "\(item.id)|\(item.revision)|2560" as NSString)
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

/// Non-blocking 1-tap background upload queue from the Downloads page to Immich.
/// Eliminates modal popups & SwiftUI sheet capture bugs while letting users keep browsing/screening smoothly!
@MainActor
final class LocalImmichUploadQueue: ObservableObject {
    static let shared = LocalImmichUploadQueue()

    private struct Job {
        let item: DownloadedPhoto
        let albumName: String
        let favorite: Bool
        let deleteAfter: Bool
    }

    @Published private(set) var isUploading = false
    @Published private(set) var totalInBatch = 0
    @Published private(set) var doneInBatch = 0
    @Published private(set) var uploadingIds: Set<String> = []
    @Published private(set) var currentFileName = ""
    @Published private(set) var lastResultMessage: String?
    @Published private(set) var lastResultIsError = false
    @Published private(set) var lastResultToken = 0

    private var queue: [Job] = []
    private var activeCount = 0
    private var succeededInBatch = 0
    private var duplicatesInBatch = 0
    private var failedInBatch = 0
    private var firstErrorInBatch = ""
    private var lastBatchAlbum = ""
    private var lastBatchDeleted = false
    private weak var latestSettings: HubSettings?

    private init() {}

    @discardableResult
    func enqueue(items: [DownloadedPhoto], settings: HubSettings) -> Int {
        latestSettings = settings
        let album = settings.dlUploadAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fav = settings.dlUploadFavorite
        let delAfter = settings.dlDeleteAfterImmichUpload

        var added = 0
        for item in items {
            if uploadingIds.contains(item.id) || queue.contains(where: { $0.item.id == item.id }) {
                continue
            }
            queue.append(Job(item: item, albumName: album, favorite: fav, deleteAfter: delAfter))
            uploadingIds.insert(item.id)
            added += 1
        }
        guard added > 0 else { return 0 }

        if !isUploading {
            totalInBatch = added
            doneInBatch = 0
            succeededInBatch = 0
            duplicatesInBatch = 0
            failedInBatch = 0
            firstErrorInBatch = ""
            lastBatchAlbum = album
            lastBatchDeleted = delAfter
            isUploading = true
        } else {
            totalInBatch += added
            lastBatchAlbum = album
            lastBatchDeleted = delAfter
        }

        pump(settings: settings)
        return added
    }

    private func pump(settings: HubSettings) {
        let maxConc = settings.isExternalDataSaver ? 1 : 2
        while activeCount < maxConc && !queue.isEmpty {
            let job = queue.removeFirst()
            activeCount += 1
            currentFileName = job.item.displayName
            Task { [weak self] in
                await self?.runJob(job, settings: settings)
            }
        }
    }

    private func runJob(_ job: Job, settings: HubSettings) async {
        defer {
            activeCount -= 1
            uploadingIds.remove(job.item.id)
            doneInBatch += 1
            if let st = latestSettings {
                pump(settings: st)
            }
            if activeCount == 0 && queue.isEmpty {
                finishBatch()
            }
        }

        if settings.mode == .hubServer && (settings.normalizedBaseURL.isEmpty || settings.activeRoute == .offline) {
            await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
        }
        guard !settings.normalizedBaseURL.isEmpty else {
            failedInBatch += 1
            if firstErrorInBatch.isEmpty {
                firstErrorInBatch = "未连接到 ImmichHub 服务端（局域网或外网不可用）"
            }
            return
        }

        do {
            let (data, mime) = try await LocalDownloadsManager.shared.readPhotoData(for: job.item)
            let (_, isDup) = try await HubAPI.shared.uploadLocalPhotoToImmich(
                settings: settings,
                data: data,
                filename: job.item.displayName,
                mime: mime,
                albumName: job.albumName,
                favorite: job.favorite
            )
            succeededInBatch += 1
            if isDup { duplicatesInBatch += 1 }
            if job.deleteAfter {
                LocalDownloadsManager.shared.deletePhotos(ids: [job.item.id])
            } else {
                LocalDownloadsManager.shared.markUploadedToImmich(ids: [job.item.id])
            }
        } catch {
            failedInBatch += 1
            if firstErrorInBatch.isEmpty {
                firstErrorInBatch = error.localizedDescription
            }
        }
    }

    private func finishBatch() {
        isUploading = false
        currentFileName = ""
        let targetText = lastBatchAlbum.isEmpty ? "Immich" : "相册「\(lastBatchAlbum)」"
        if failedInBatch == 0 && succeededInBatch > 0 {
            Haptics.success()
            let dupNote = duplicatesInBatch > 0 ? "（含 \(duplicatesInBatch) 张已存在）" : ""
            let delNote = lastBatchDeleted ? "，已清理本地副本" : ""
            lastResultIsError = false
            lastResultMessage = "已上传 \(succeededInBatch) 张到 \(targetText)\(dupNote)\(delNote)"
        } else if succeededInBatch > 0 {
            Haptics.warning()
            lastResultIsError = true
            lastResultMessage = "上传完成：成功 \(succeededInBatch) 张，失败 \(failedInBatch) 张（\(firstErrorInBatch)）"
        } else if failedInBatch > 0 {
            Haptics.warning()
            lastResultIsError = true
            lastResultMessage = "上传失败：\(firstErrorInBatch)"
        }
        lastResultToken += 1
    }
}
