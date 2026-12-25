import Foundation
import UIKit
import ImageIO

final class OpenListAPI: @unchecked Sendable {
    static let shared = OpenListAPI()

    private final class InFlightEntry: @unchecked Sendable {
        let task: Task<UIImage, Error>
        var waiters: Int = 0
        init(task: Task<UIImage, Error>) { self.task = task }
    }

    private final class RawMediaBox: NSObject {
        let data: Data
        let mime: String
        init(data: Data, mime: String) {
            self.data = data
            self.mime = mime
        }
    }

    private let lanSession: URLSession
    private let vpsSession: URLSession
    // Dedicated express-lane sessions for active Viewer photo / Share / Crop so foreground NEVER queues behind grid tiles!
    private let lanPrioritySession: URLSession
    private let vpsPrioritySession: URLSession
    // Dedicated API control session so softDelete / favorite / random / trash NEVER stall behind slow image sockets!
    private let apiSession: URLSession
    private let imageCache = NSCache<NSString, UIImage>()
    private let originalCache = NSCache<NSString, UIImage>()
    private let rawOrigCache = NSCache<NSString, RawMediaBox>()
    private var cacheBusters: [String: String] = [:]
    private let busterLock = NSLock()
    private var inFlight: [String: InFlightEntry] = [:]
    private let inFlightLock = NSLock()

    private let diskCacheDir: URL
    private let diskQueue = DispatchQueue(label: "com.immichhub.ol.diskcache", qos: .utility)
    private var diskWriteCounter = 0
    private let diskCacheMaxBytes: Int64 = 600 * 1024 * 1024
    private let diskCacheTargetBytes: Int64 = 420 * 1024 * 1024

    // Persistent sliding-window concurrent prefetchers: keep in-flight upcoming photos alive across swipes/deletes!
    let viewerPrefetchWindow = OpenListPrefetchWindow()
    let gridPrefetchWindow = OpenListPrefetchWindow()

    private init() {
        let lanCfg = URLSessionConfiguration.default
        lanCfg.timeoutIntervalForRequest = 15
        lanCfg.timeoutIntervalForResource = 60
        lanCfg.httpMaximumConnectionsPerHost = 10
        lanCfg.waitsForConnectivity = true
        self.lanSession = URLSession(configuration: lanCfg)

        let vpsCfg = URLSessionConfiguration.default
        vpsCfg.timeoutIntervalForRequest = 10
        vpsCfg.timeoutIntervalForResource = 45
        vpsCfg.httpMaximumConnectionsPerHost = 4
        vpsCfg.waitsForConnectivity = true
        self.vpsSession = URLSession(configuration: vpsCfg)

        let lanPrioCfg = URLSessionConfiguration.default
        lanPrioCfg.timeoutIntervalForRequest = 15
        lanPrioCfg.timeoutIntervalForResource = 60
        lanPrioCfg.httpMaximumConnectionsPerHost = 6
        lanPrioCfg.waitsForConnectivity = true
        self.lanPrioritySession = URLSession(configuration: lanPrioCfg)

        let vpsPrioCfg = URLSessionConfiguration.default
        vpsPrioCfg.timeoutIntervalForRequest = 8
        vpsPrioCfg.timeoutIntervalForResource = 30
        vpsPrioCfg.httpMaximumConnectionsPerHost = 3
        vpsPrioCfg.waitsForConnectivity = true
        self.vpsPrioritySession = URLSession(configuration: vpsPrioCfg)

        let apiCfg = URLSessionConfiguration.default
        apiCfg.timeoutIntervalForRequest = 12
        apiCfg.timeoutIntervalForResource = 60
        apiCfg.httpMaximumConnectionsPerHost = 4
        apiCfg.waitsForConnectivity = true
        self.apiSession = URLSession(configuration: apiCfg)

        imageCache.countLimit = 400
        imageCache.totalCostLimit = 110 * 1024 * 1024
        originalCache.countLimit = 16
        originalCache.totalCostLimit = 220 * 1024 * 1024
        rawOrigCache.countLimit = 12
        rawOrigCache.totalCostLimit = 128 * 1024 * 1024

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("OpenListImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDir = dir
    }

    private func session(for settings: HubSettings, highPriority: Bool = false) -> URLSession {
        if highPriority {
            return settings.isOpenListVPS ? vpsPrioritySession : lanPrioritySession
        }
        return settings.isOpenListVPS ? vpsSession : lanSession
    }

    private func makeRequest(settings: HubSettings, path: String, method: String = "GET", timeout: TimeInterval = 30) throws -> URLRequest {
        let base = settings.olNormalizedBaseURL
        guard !base.isEmpty, let url = URL(string: base + path) else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        let tok = settings.olEffectiveToken
        if !tok.isEmpty {
            req.setValue(tok, forHTTPHeaderField: "X-API-Token")
        }
        return req
    }

    private func performDataRequest(_ req: URLRequest, using sess: URLSession, priority: Float = URLSessionTask.defaultPriority) async throws -> (Data, URLResponse) {
        final class TaskBox: @unchecked Sendable {
            let lock = NSLock()
            var dataTask: URLSessionDataTask?
            var cancelled = false
            var resumed = false
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                func finish(_ result: Result<(Data, URLResponse), Error>) {
                    box.lock.lock()
                    let shouldResume = !box.resumed
                    box.resumed = true
                    box.lock.unlock()
                    guard shouldResume else { return }
                    continuation.resume(with: result)
                }

                let dt = sess.dataTask(with: req) { data, response, error in
                    if let error = error {
                        finish(.failure(error))
                        return
                    }
                    guard let data = data, let response = response else {
                        finish(.failure(HubAPIError.invalidImage))
                        return
                    }
                    finish(.success((data, response)))
                }
                dt.priority = priority
                box.lock.lock()
                box.dataTask = dt
                let alreadyCancelled = box.cancelled
                box.lock.unlock()
                if alreadyCancelled {
                    finish(.failure(CancellationError()))
                } else {
                    dt.resume()
                }
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            let dt = box.dataTask
            box.lock.unlock()
            dt?.cancel()
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, data: Data, response: URLResponse) throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw HubAPIError.httpError(0, "无 HTTP 响应")
        }
        if http.statusCode >= 300 {
            let msg = Self.extractDetail(from: data) ?? "HTTP \(http.statusCode)"
            throw HubAPIError.httpError(http.statusCode, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func extractDetail(from data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let detail = obj["detail"] as? String, !detail.isEmpty {
            return detail
        }
        return String(data: data, encoding: .utf8)?.prefix(180).description
    }

    // MARK: - Cache Helpers (Cross-route LAN <-> VPS shared cache by fileId + mode!)

    func cacheBuster(for id: String) -> String {
        busterLock.lock()
        defer { busterLock.unlock() }
        return cacheBusters[id] ?? ""
    }

    func bumpCacheBuster(for id: String) {
        busterLock.lock()
        let oldBuster = cacheBusters[id] ?? ""
        cacheBusters[id] = String(Int(Date().timeIntervalSince1970 * 1000))
        busterLock.unlock()
        for mode in ["thumb", "preview", "original", "origraw"] {
            let keys = oldBuster.isEmpty ? ["\(mode)|\(id)"] : ["\(mode)|\(id)", "\(mode)|\(id)|\(oldBuster)"]
            for key in keys {
                imageCache.removeObject(forKey: key as NSString)
                originalCache.removeObject(forKey: key as NSString)
                rawOrigCache.removeObject(forKey: key as NSString)
                diskQueue.async { [diskCacheDir] in
                    try? FileManager.default.removeItem(at: diskCacheDir.appendingPathComponent(Self.safeFileName(key)))
                }
            }
        }
    }

    /// Immediately seeds memory & raw-data cache with a locally edited UIImage so switching back to the viewer/grid
    /// OR immediately tapping Share / Crop shows & uses the edited result in 0ms without re-downloading!
    func seedImageCache(for id: String, image: UIImage, rawData: Data? = nil, mime: String = "image/jpeg") {
        let buster = String(Int(Date().timeIntervalSince1970 * 1000))
        busterLock.lock()
        cacheBusters[id] = buster
        busterLock.unlock()
        let cost = max(1, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        for mode in ["thumb", "preview", "original"] {
            let key = "\(mode)|\(id)|\(buster)"
            let plainKey = "\(mode)|\(id)"
            let cache = (mode == "original") ? originalCache : imageCache
            cache.setObject(image, forKey: key as NSString, cost: cost)
            cache.setObject(image, forKey: plainKey as NSString, cost: cost)
        }
        if let raw = rawData, !raw.isEmpty {
            let rawKey = "origraw|\(id)|\(buster)"
            let box = RawMediaBox(data: raw, mime: mime)
            rawOrigCache.setObject(box, forKey: rawKey as NSString, cost: raw.count)
            diskWrite(key: rawKey, data: raw)
        }
    }

    func clearCache() {
        imageCache.removeAllObjects()
        originalCache.removeAllObjects()
        rawOrigCache.removeAllObjects()
        diskQueue.async { [diskCacheDir] in
            if let files = try? FileManager.default.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: nil) {
                for f in files { try? FileManager.default.removeItem(at: f) }
            }
        }
    }

    private static func safeFileName(_ key: String) -> String {
        key.replacingOccurrences(of: "|", with: "_").replacingOccurrences(of: "/", with: "_")
    }

    private func diskRead(key: String) -> Data? {
        let url = diskCacheDir.appendingPathComponent(Self.safeFileName(key))
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        diskQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    private func diskWrite(key: String, data: Data) {
        guard !data.isEmpty, data.count <= 32 * 1024 * 1024 else { return }
        let url = diskCacheDir.appendingPathComponent(Self.safeFileName(key))
        diskQueue.async { [weak self] in
            guard let self else { return }
            try? data.write(to: url, options: .atomic)
            self.diskWriteCounter += 1
            if self.diskWriteCounter % 50 == 0 {
                self.trimDiskCacheLocked()
            }
        }
    }

    private func trimDiskCacheLocked() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: .skipsHiddenFiles) else { return }
        var total: Int64 = 0
        var entries: [(URL, Int64, Date)] = []
        for u in urls {
            if let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                let sz = Int64(vals.fileSize ?? 0)
                total += sz
                entries.append((u, sz, vals.contentModificationDate ?? .distantPast))
            }
        }
        guard total > diskCacheMaxBytes else { return }
        entries.sort { $0.2 < $1.2 }
        for (u, sz, _) in entries {
            if total <= diskCacheTargetBytes { break }
            if (try? fm.removeItem(at: u)) != nil { total -= sz }
        }
    }

    private static func sniffMIME(from data: Data, fallback: String = "image/jpeg") -> String {
        guard data.count >= 12 else { return fallback }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "image/png" }
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return "image/jpeg" }
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "image/gif" }
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return "image/webp" }
        return fallback
    }

    private static func decodeImageOffThread(data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                if maxPixelSize > 0,
                   let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let pw = props[kCGImagePropertyPixelWidth] as? Int,
                   let ph = props[kCGImagePropertyPixelHeight] as? Int,
                   max(pw, ph) > maxPixelSize {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
                        return UIImage(cgImage: cgThumb, scale: 1.0, orientation: .up)
                    }
                }
            }
            guard let raw = UIImage(data: data) else { return nil }
            return raw.preparingForDisplay() ?? raw
        }.value
    }

    func cachedOriginalImage(for fileId: String) -> UIImage? {
        let buster = cacheBuster(for: fileId)
        let key = buster.isEmpty ? "original|\(fileId)" : "original|\(fileId)|\(buster)"
        return originalCache.object(forKey: key as NSString)
    }

    func cachedThumbOrPreviewImage(for fileId: String) -> UIImage? {
        let buster = cacheBuster(for: fileId)
        for c in ["preview", "thumb"] {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            if let hit = imageCache.object(forKey: key as NSString) {
                return hit
            }
        }
        return nil
    }

    func hasCachedOriginalData(for fileId: String) -> Bool {
        let buster = cacheBuster(for: fileId)
        let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
        if rawOrigCache.object(forKey: rawKey as NSString) != nil {
            return true
        }
        let origKey = buster.isEmpty ? "original|\(fileId)" : "original|\(fileId)|\(buster)"
        for k in [rawKey, origKey] {
            let u = diskCacheDir.appendingPathComponent(Self.safeFileName(k))
            if FileManager.default.fileExists(atPath: u.path) {
                return true
            }
        }
        return false
    }

    /// Reads already-cached lossless original raw bytes from RAM (0ms) or disk (<5ms) without any network request.
    func cachedOriginalData(for fileId: String) -> (Data, String)? {
        let buster = cacheBuster(for: fileId)
        let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
        if let box = rawOrigCache.object(forKey: rawKey as NSString) {
            return (box.data, box.mime)
        }
        let origKey = buster.isEmpty ? "original|\(fileId)" : "original|\(fileId)|\(buster)"
        for k in [rawKey, origKey] {
            if let data = diskRead(key: k) {
                let mime = Self.sniffMIME(from: data)
                rawOrigCache.setObject(RawMediaBox(data: data, mime: mime), forKey: rawKey as NSString, cost: data.count)
                return (data, mime)
            }
        }
        return nil
    }

    /// Rotates lossless raw image bytes completely off the main thread (preserving PNG alpha when PNG).
    static func rotateRawBytesOffThread(data: Data, mime: String, degrees: CGFloat) async -> (Data, String)? {
        await Task.detached(priority: .userInitiated) { () -> (Data, String)? in
            guard let src = UIImage(data: data) else { return nil }
            let rotated = src.rotatedByDegrees(degrees)
            let isPNG = mime.lowercased().contains("png")
            if isPNG, let png = rotated.pngData() {
                return (png, "image/png")
            }
            if let jpg = rotated.jpegData(compressionQuality: 0.94) {
                return (jpg, "image/jpeg")
            }
            return nil
        }.value
    }

    func cachedImmediateImage(for fileId: String) -> UIImage? {
        let buster = cacheBuster(for: fileId)
        for c in ["original", "preview", "thumb"] {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            let cache = (c == "original") ? originalCache : imageCache
            if let hit = cache.object(forKey: key as NSString) {
                return hit
            }
        }
        return nil
    }

    private func cachedUIImageMemory(for fileId: String, mode: String, buster: String) -> UIImage? {
        let candidates: [String]
        switch mode {
        case "thumb": candidates = ["thumb", "preview", "original"]
        case "preview": candidates = ["preview", "original"]
        default: candidates = ["original"]
        }
        for c in candidates {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            let cache = (c == "original") ? originalCache : imageCache
            if let hit = cache.object(forKey: key as NSString) {
                return hit
            }
        }
        return nil
    }

    private func cachedUIImageFromDisk(for fileId: String, mode: String, buster: String, maxPixelSize: Int) async -> UIImage? {
        let candidates: [String]
        switch mode {
        case "thumb": candidates = ["thumb", "preview", "original"]
        case "preview": candidates = ["preview", "original"]
        default: candidates = ["original", "origraw"]
        }
        for c in candidates {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            if let raw = diskRead(key: key),
               let img = await Self.decodeImageOffThread(data: raw, maxPixelSize: maxPixelSize) {
                let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                let isOrig = (c == "original" || c == "origraw")
                let cache = isOrig ? originalCache : imageCache
                let storeKey = isOrig
                    ? (buster.isEmpty ? "original|\(fileId)" : "original|\(fileId)|\(buster)")
                    : key
                cache.setObject(img, forKey: storeKey as NSString, cost: max(1, cost))
                if isOrig {
                    let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
                    rawOrigCache.setObject(RawMediaBox(data: raw, mime: Self.sniffMIME(from: raw)), forKey: rawKey as NSString, cost: raw.count)
                }
                return img
            }
        }
        return nil
    }

    // MARK: - Media Fetch (Coalesced, Cancellable, Priority-Aware, Skip-to-Back & Corrupt-Aware)

    func isCachedLocally(fileId: String, mode: String) -> Bool {
        let buster = cacheBuster(for: fileId)
        if cachedUIImageMemory(for: fileId, mode: mode, buster: buster) != nil {
            return true
        }
        let candidates: [String]
        switch mode {
        case "thumb": candidates = ["thumb", "preview", "original"]
        case "preview": candidates = ["preview", "original"]
        default: candidates = ["original", "origraw"]
        }
        for c in candidates {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            let url = diskCacheDir.appendingPathComponent(Self.safeFileName(key))
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
        }
        return false
    }

    /// Pre-decodes a disk-cached image into RAM cache off-thread so swiping to the next photo is 0ms instant!
    /// Uses 2560px display cap for LAN originals (2.25x less RAM & 2x faster decode than 3840px while preserving
    /// full iPhone Retina sharpness; lossless raw bytes stay intact in disk/rawOrigCache for Crop/Share/Save).
    func warmMemoryCacheFromDisk(fileId: String, mode: String) {
        let buster = cacheBuster(for: fileId)
        if cachedUIImageMemory(for: fileId, mode: mode, buster: buster) != nil { return }
        let maxPixelSize = (mode == "thumb") ? 720 : ((mode == "preview") ? 2048 : 2560)
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.cachedUIImageFromDisk(for: fileId, mode: mode, buster: buster, maxPixelSize: maxPixelSize)
        }
    }

    /// Downloads raw original bytes straight into iPhone NVMe disk cache WITHOUT decoding into RAM `originalCache`,
    /// preventing far-ahead 15-20MB LAN photos (offsets 7..16) from evicting near-ahead photos (offsets 1..6)!
    func prefetchRawToDiskOnly(settings: HubSettings, fileId: String, mode: String) async {
        if isCachedLocally(fileId: fileId, mode: mode) { return }
        let buster = cacheBuster(for: fileId)
        var path = "/api/openlist/media/\(fileId)?mode=\(mode)&prefetch=1"
        if !buster.isEmpty { path += "&t=\(buster)" }
        guard let req = try? makeRequest(settings: settings, path: path, method: "GET", timeout: 15) else { return }
        let sess = session(for: settings, highPriority: false)
        do {
            let (data, resp) = try await performDataRequest(req, using: sess, priority: URLSessionTask.lowPriority)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else { return }
            let mime = http.value(forHTTPHeaderField: "Content-Type") ?? Self.sniffMIME(from: data)
            if HubAPIError.looksLikeNonImage(data, mime: mime) != nil { return }
            if mode == "original" {
                let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
                diskWrite(key: rawKey, data: data)
            } else {
                let baseKey = buster.isEmpty ? "\(mode)|\(fileId)" : "\(mode)|\(fileId)|\(buster)"
                diskWrite(key: baseKey, data: data)
            }
        } catch {
            // Best-effort disk warm
        }
    }

    /// Stores a streamed frame from POST /api/openlist/media-batch into disk cache (and RAM cache if near the viewer cursor).
    func ingestStreamedBatchFrame(fileId: String, mode: String, body: Data, preDecodeToRAM: Bool) {
        guard !body.isEmpty else { return }
        let buster = cacheBuster(for: fileId)
        let baseKey = buster.isEmpty ? "\(mode)|\(fileId)" : "\(mode)|\(fileId)|\(buster)"
        let mime = Self.sniffMIME(from: body)
        if HubAPIError.looksLikeNonImage(body, mime: mime) != nil { return }

        if mode == "original" {
            let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
            rawOrigCache.setObject(RawMediaBox(data: body, mime: mime), forKey: rawKey as NSString, cost: body.count)
            diskWrite(key: rawKey, data: body)
        } else {
            diskWrite(key: baseKey, data: body)
        }

        if preDecodeToRAM {
            let maxPixelSize = (mode == "thumb") ? 720 : ((mode == "preview") ? 2048 : 3840)
            Task.detached(priority: .utility) { [weak self] in
                guard let self, let img = await Self.decodeImageOffThread(data: body, maxPixelSize: maxPixelSize) else { return }
                let cost = max(1, Int(img.size.width * img.size.height * img.scale * img.scale * 4))
                let cache = (mode == "original") ? self.originalCache : self.imageCache
                cache.setObject(img, forKey: baseKey as NSString, cost: cost)
            }
        }
    }

    /// Streams up to 20 cached images in ONE warm BBR TCP connection via POST /api/openlist/media-batch,
    /// parsing OLB1 binary frames straight from kernel Data chunks with zero per-byte overhead and 8s stall timeout.
    func streamMediaBatch(
        settings: HubSettings,
        ids: [String],
        mode: String,
        preDecodeIds: Set<String>
    ) async -> (supported: Bool, received: Set<String>, missed: Set<String>) {
        guard !ids.isEmpty else { return (true, [], []) }
        guard var req = try? makeRequest(settings: settings, path: "/api/openlist/media-batch", method: "POST", timeout: 8) else {
            return (true, [], [])
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["ids": ids, "mode": mode])

        final class BatchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
            let mode: String
            let preDecodeIds: Set<String>
            let onFrame: (String, UInt8, Data) -> Void
            let lock = NSLock()
            var httpStatus: Int = 0
            var parsedMagic = false
            var buffer = Data()
            var received = Set<String>()
            var missed = Set<String>()
            var finished = false
            var continuation: CheckedContinuation<(Bool, Set<String>, Set<String>), Never>?

            init(mode: String, preDecodeIds: Set<String>, onFrame: @escaping (String, UInt8, Data) -> Void) {
                self.mode = mode
                self.preDecodeIds = preDecodeIds
                self.onFrame = onFrame
            }

            func complete(supported: Bool) {
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                let cont = continuation
                continuation = nil
                let rec = received
                let mis = missed
                lock.unlock()
                cont?.resume(returning: (supported, rec, mis))
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                lock.lock()
                httpStatus = code
                lock.unlock()
                if code == 404 || code == 405 {
                    completionHandler(.cancel)
                    complete(supported: false)
                    return
                }
                if code != 200 {
                    completionHandler(.cancel)
                    complete(supported: true)
                    return
                }
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                lock.lock()
                buffer.append(data)
                var readyFrames: [(String, UInt8, Data)] = []
                if !parsedMagic {
                    if buffer.count < 4 {
                        lock.unlock()
                        return
                    }
                    let magic = Data(buffer.prefix(4))
                    if magic != Data("OLB1".utf8) {
                        lock.unlock()
                        dataTask.cancel()
                        complete(supported: false)
                        return
                    }
                    buffer.removeFirst(4)
                    parsedMagic = true
                }
                while true {
                    if buffer.count < 2 { break }
                    let idLen = Int(buffer[buffer.startIndex]) << 8 | Int(buffer[buffer.startIndex + 1])
                    let hdrLen = 2 + idLen + 1 + 4
                    if buffer.count < hdrLen { break }
                    let sIdx = buffer.startIndex
                    let st = buffer[sIdx + 2 + idLen]
                    let b0 = UInt32(buffer[sIdx + 2 + idLen + 1]) << 24
                    let b1 = UInt32(buffer[sIdx + 2 + idLen + 2]) << 16
                    let b2 = UInt32(buffer[sIdx + 2 + idLen + 3]) << 8
                    let b3 = UInt32(buffer[sIdx + 2 + idLen + 4])
                    let bodyLen = Int(b0 | b1 | b2 | b3)
                    if bodyLen < 0 || bodyLen > 32 * 1024 * 1024 {
                        lock.unlock()
                        dataTask.cancel()
                        complete(supported: true)
                        return
                    }
                    if buffer.count < hdrLen + bodyLen { break }
                    let idData = buffer.subdata(in: (sIdx + 2)..<(sIdx + 2 + idLen))
                    let fid = String(data: idData, encoding: .utf8) ?? ""
                    let body = bodyLen > 0 ? buffer.subdata(in: (sIdx + hdrLen)..<(sIdx + hdrLen + bodyLen)) : Data()
                    buffer.removeFirst(hdrLen + bodyLen)
                    if !fid.isEmpty {
                        if st == 0 && !body.isEmpty {
                            received.insert(fid)
                        } else if st == 1 {
                            missed.insert(fid)
                        }
                        readyFrames.append((fid, st, body))
                    }
                }
                lock.unlock()

                for (fid, st, body) in readyFrames {
                    onFrame(fid, st, body)
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                let stCode: Int = lock.withLock { httpStatus }
                complete(supported: stCode != 404 && stCode != 405)
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 32
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.waitsForConnectivity = false

        let delegate = BatchDelegate(mode: mode, preDecodeIds: preDecodeIds) { [weak self] fid, st, body in
            if st == 0 && !body.isEmpty {
                self?.ingestStreamedBatchFrame(fileId: fid, mode: mode, body: body, preDecodeToRAM: preDecodeIds.contains(fid))
            }
        }
        let sess = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let dataTask = sess.dataTask(with: req)
        dataTask.priority = URLSessionTask.defaultPriority

        let result: (Bool, Set<String>, Set<String>) = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                delegate.lock.lock()
                if delegate.finished {
                    let rec = delegate.received
                    let mis = delegate.missed
                    delegate.lock.unlock()
                    cont.resume(returning: (true, rec, mis))
                    return
                }
                delegate.continuation = cont
                delegate.lock.unlock()
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
            delegate.complete(supported: true)
        }
        sess.finishTasksAndInvalidate()
        return result
    }

    func fetchImage(settings: HubSettings, fileId: String, mode: String, highPriority: Bool = false, deferIfMiss: Bool = false, prefetch: Bool = false) async throws -> UIImage {
        let buster = cacheBuster(for: fileId)
        if let hit = cachedUIImageMemory(for: fileId, mode: mode, buster: buster) {
            return hit
        }

        let maxPixelSize: Int
        switch mode {
        case "thumb": maxPixelSize = 720
        case "preview": maxPixelSize = 2048
        default: maxPixelSize = 2560
        }

        if let diskHit = await cachedUIImageFromDisk(for: fileId, mode: mode, buster: buster, maxPixelSize: maxPixelSize) {
            return diskHit
        }

        let baseKey = buster.isEmpty ? "\(mode)|\(fileId)" : "\(mode)|\(fileId)|\(buster)"
        let pfKey = baseKey + "|pf"
        let deferKey = baseKey + "|defer"
        let isFastVPSPreview = settings.isOpenListVPS && mode == "preview"
        let key: String
        if prefetch {
            key = pfKey
        } else if deferIfMiss {
            key = deferKey
        } else {
            key = baseKey
        }
        let priority = highPriority ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
        let sess = session(for: settings, highPriority: highPriority)

        // Fast-path: if foreground VPS preview sees an in-flight prefetch, wait AT MOST 2.2s on it
        // instead of ever stalling 20s behind a dead cross-border prefetch socket!
        if isFastVPSPreview && highPriority && !prefetch {
            let existingPf: Task<UIImage, Error>? = inFlightLock.withLock { inFlight[pfKey]?.task }
            if let pfTask = existingPf {
                let quickHit: UIImage? = await withTaskGroup(of: UIImage?.self) { group in
                    group.addTask { try? await pfTask.value }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
                if let img = quickHit {
                    return img
                }
                if let memHit = cachedUIImageMemory(for: fileId, mode: mode, buster: buster) {
                    return memHit
                }
            }
        }

        let entry: InFlightEntry = inFlightLock.withLock {
            if prefetch {
                if let existing = inFlight[pfKey] {
                    existing.waiters += 1
                    return existing
                }
            } else if deferIfMiss {
                if !isFastVPSPreview, let existing = inFlight[pfKey] {
                    existing.waiters += 1
                    return existing
                }
                if let existing = inFlight[deferKey] {
                    existing.waiters += 1
                    return existing
                }
            } else {
                if let existing = inFlight[baseKey] {
                    existing.waiters += 1
                    return existing
                }
            }
            let t = Task<UIImage, Error> {
                var path = "/api/openlist/media/\(fileId)?mode=\(mode)"
                if prefetch {
                    path += "&prefetch=1"
                } else if deferIfMiss {
                    path += "&defer_miss=1"
                }
                if !buster.isEmpty { path += "&t=\(buster)" }
                var lastErr: Error = HubAPIError.invalidImage
                // For foreground VPS previews, allow 1 immediate fresh-socket retry on TCP stall/drop (kills 20s hangs!)
                let maxAttempts: Int
                if prefetch {
                    maxAttempts = 1
                } else if isFastVPSPreview && highPriority {
                    maxAttempts = 2
                } else if deferIfMiss {
                    maxAttempts = 1
                } else {
                    maxAttempts = 3
                }
                let backoffsNs: [UInt64] = isFastVPSPreview ? [150_000_000] : [900_000_000, 2_200_000_000]
                for attempt in 0..<maxAttempts {
                    if Task.isCancelled { throw CancellationError() }
                    // Re-check local cache before retry in case streaming batch just delivered this exact photo!
                    if attempt > 0 {
                        if let memHit = self.cachedUIImageMemory(for: fileId, mode: mode, buster: buster) {
                            return memHit
                        }
                        if let dHit = await self.cachedUIImageFromDisk(for: fileId, mode: mode, buster: buster, maxPixelSize: maxPixelSize) {
                            return dHit
                        }
                    }
                    do {
                        let reqTimeout: TimeInterval
                        if isFastVPSPreview {
                            reqTimeout = (attempt == 0) ? (prefetch ? 8 : 6.5) : 6.0
                        } else {
                            reqTimeout = (deferIfMiss || prefetch) ? (mode == "original" ? 30 : 12) : (mode == "original" ? 120 : 30)
                        }
                        var req = try self.makeRequest(settings: settings, path: path, method: "GET", timeout: reqTimeout)
                        let useFreshSocket = (isFastVPSPreview && attempt > 0)
                        var activeSess = sess
                        var tempSess: URLSession? = nil
                        if useFreshSocket {
                            // Bypass any half-open keep-alive socket with a crisp fresh TCP connection!
                            let eCfg = URLSessionConfiguration.ephemeral
                            eCfg.timeoutIntervalForRequest = 6.0
                            eCfg.timeoutIntervalForResource = 12.0
                            eCfg.waitsForConnectivity = false
                            let es = URLSession(configuration: eCfg)
                            tempSess = es
                            activeSess = es
                            req.setValue("close", forHTTPHeaderField: "Connection")
                        }
                        defer { tempSess?.finishTasksAndInvalidate() }

                        let (data, resp) = try await self.performDataRequest(req, using: activeSess, priority: priority)
                        guard let http = resp as? HTTPURLResponse else {
                            throw HubAPIError.invalidImage
                        }
                        if http.statusCode == 202 {
                            throw HubAPIError.warmingDeferred
                        }
                        if http.statusCode == 422 || http.value(forHTTPHeaderField: "X-Image-Corrupt") == "1" {
                            throw HubAPIError.corruptImage(Self.extractDetail(from: data) ?? "该文件不是有效图片（可能已损坏）")
                        }
                        guard http.statusCode == 200 else {
                            let err = HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "图片加载失败")
                            throw err
                        }
                        if Task.isCancelled { throw CancellationError() }
                        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? Self.sniffMIME(from: data)
                        if let nonImgReason = HubAPIError.looksLikeNonImage(data, mime: mime) {
                            throw HubAPIError.corruptImage(nonImgReason)
                        }
                        guard let img = await Self.decodeImageOffThread(data: data, maxPixelSize: maxPixelSize) else {
                            if data.count < 64 * 1024 {
                                throw HubAPIError.corruptImage("图片数据损坏，无法解析")
                            }
                            throw HubAPIError.invalidImage
                        }
                        let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                        let cache = (mode == "original") ? self.originalCache : self.imageCache
                        cache.setObject(img, forKey: baseKey as NSString, cost: max(1, cost))
                        if mode == "original" {
                            let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"
                            self.rawOrigCache.setObject(RawMediaBox(data: data, mime: mime), forKey: rawKey as NSString, cost: data.count)
                            self.diskWrite(key: rawKey, data: data)
                        } else {
                            self.diskWrite(key: baseKey, data: data)
                        }
                        return img
                    } catch {
                        lastErr = error
                        if Task.isCancelled { throw error }
                        if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
                        if case HubAPIError.warmingDeferred = error { throw error }
                        if case HubAPIError.corruptImage = error { throw error }
                        if case HubAPIError.httpError(let code, _) = error, code >= 400 && code < 500 { throw error }
                        if attempt < backoffsNs.count && attempt + 1 < maxAttempts {
                            try? await Task.sleep(nanoseconds: backoffsNs[attempt])
                        }
                    }
                }
                throw lastErr
            }
            let e = InFlightEntry(task: t)
            e.waiters = 1
            inFlight[key] = e
            return e
        }

        final class ReleaseOnce: @unchecked Sendable {
            let lock = NSLock()
            var released = false
        }
        let once = ReleaseOnce()
        let release: @Sendable () -> Void = { [weak self] in
            once.lock.lock()
            let should = !once.released
            once.released = true
            once.lock.unlock()
            guard should, let self else { return }
            self.inFlightLock.lock()
            entry.waiters -= 1
            if entry.waiters <= 0 {
                entry.task.cancel()
                for k in [key, pfKey, deferKey, baseKey] {
                    if self.inFlight[k] === entry {
                        self.inFlight.removeValue(forKey: k)
                    }
                }
            }
            self.inFlightLock.unlock()
        }

        defer { release() }
        return try await withTaskCancellationHandler {
            try await entry.task.value
        } onCancel: {
            release()
        }
    }

    /// Returns lossless original raw bytes — checking RAM & disk caches first so Share / Save / Crop
    /// NEVER trigger a duplicate download when the original was already loaded!
    func fetchOriginalData(settings: HubSettings, fileId: String) async throws -> (Data, String) {
        let buster = cacheBuster(for: fileId)
        let rawKey = buster.isEmpty ? "origraw|\(fileId)" : "origraw|\(fileId)|\(buster)"

        // 1. Instant 0ms RAM raw-bytes hit
        if let box = rawOrigCache.object(forKey: rawKey as NSString) {
            return (box.data, box.mime)
        }

        // 2. Instant <5ms local disk cache hit
        let origKey = buster.isEmpty ? "original|\(fileId)" : "original|\(fileId)|\(buster)"
        for k in [rawKey, origKey] {
            if let cached = diskRead(key: k) {
                let mime = Self.sniffMIME(from: cached)
                rawOrigCache.setObject(RawMediaBox(data: cached, mime: mime), forKey: rawKey as NSString, cost: cached.count)
                return (cached, mime)
            }
        }

        // 3. If an original download is already in-flight (e.g. Viewer is currently fetching it), wait for it first!
        let existingTask: Task<UIImage, Error>? = inFlightLock.withLock {
            inFlight[origKey]?.task
        }
        if let t = existingTask {
            _ = try? await t.value
            if let box = rawOrigCache.object(forKey: rawKey as NSString) {
                return (box.data, box.mime)
            }
            if let cached = diskRead(key: rawKey) {
                let mime = Self.sniffMIME(from: cached)
                return (cached, mime)
            }
        }

        // 4. Network fetch with up to 3 automatic retries on transient errors + immediate cancellation support
        var path = "/api/openlist/media/\(fileId)?mode=original"
        if !buster.isEmpty { path += "&t=\(buster)" }
        var lastErr: Error = HubAPIError.invalidImage
        let backoffsNs: [UInt64] = [500_000_000, 1_500_000_000]
        for attempt in 0..<3 {
            if Task.isCancelled { throw CancellationError() }
            do {
                let req = try makeRequest(settings: settings, path: path, method: "GET", timeout: 150)
                let (data, resp) = try await performDataRequest(req, using: session(for: settings, highPriority: true), priority: URLSessionTask.highPriority)
                if Task.isCancelled { throw CancellationError() }
                guard let http = resp as? HTTPURLResponse else {
                    throw HubAPIError.invalidImage
                }
                if http.statusCode == 422 || http.value(forHTTPHeaderField: "X-Image-Corrupt") == "1" {
                    throw HubAPIError.corruptImage(Self.extractDetail(from: data) ?? "该文件不是有效图片（可能已损坏）")
                }
                guard http.statusCode == 200 else {
                    let err = HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "下载原图失败")
                    throw err
                }
                let mime = http.value(forHTTPHeaderField: "Content-Type") ?? Self.sniffMIME(from: data)
                if let nonImgReason = HubAPIError.looksLikeNonImage(data, mime: mime) {
                    throw HubAPIError.corruptImage(nonImgReason)
                }
                rawOrigCache.setObject(RawMediaBox(data: data, mime: mime), forKey: rawKey as NSString, cost: data.count)
                diskWrite(key: rawKey, data: data)
                return (data, mime)
            } catch {
                lastErr = error
                if Task.isCancelled { throw error }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
                if case HubAPIError.corruptImage = error { throw error }
                if case HubAPIError.httpError(let code, _) = error, code >= 400 && code < 500 { throw error }
                if attempt < backoffsNs.count {
                    try? await Task.sleep(nanoseconds: backoffsNs[attempt])
                }
            }
        }
        throw lastErr
    }

    /// Returns full unscaled lossless UIImage for Crop/Flip editor, reusing cached raw bytes (0 network on LAN!)
    /// and decoding completely off the main UI thread.
    func fetchRawOriginalImage(settings: HubSettings, fileId: String) async throws -> UIImage {
        let (data, _) = try await fetchOriginalData(settings: settings, fileId: fileId)
        guard let img = await Self.decodeImageOffThread(data: data, maxPixelSize: 0) else {
            throw HubAPIError.invalidImage
        }
        return img
    }

    // MARK: - API Calls (Dedicated apiSession -> NEVER blocked by grid image downloads!)

    func health(settings: HubSettings) async throws -> OpenListHealthResponse {
        let req = try makeRequest(settings: settings, path: "/api/openlist/health", method: "GET", timeout: 10)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListHealthResponse.self, data: data, response: resp)
    }

    func browse(settings: HubSettings, path: String) async throws -> OpenListBrowseResponse {
        let q = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "%2F"
        let req = try makeRequest(settings: settings, path: "/api/openlist/browse?path=\(q)", method: "GET", timeout: 45)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListBrowseResponse.self, data: data, response: resp)
    }

    func setFolders(settings: HubSettings, folders: [String], scan: Bool = true) async throws -> OpenListHealthResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/folders", method: "POST", timeout: 25)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["folders": folders, "scan": scan])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListHealthResponse.self, data: data, response: resp)
    }

    func triggerScan(settings: HubSettings, refresh: Bool = false) async throws {
        var req = try makeRequest(settings: settings, path: "/api/openlist/scan", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["refresh": refresh])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "启动扫描失败")
        }
    }

    func fetchRandom(settings: HubSettings, count: Int, exclude: [String] = [], forceRefresh: Bool = false) async throws -> [OpenListItem] {
        if exclude.isEmpty {
            let suffix = forceRefresh ? "&refresh=1" : ""
            let req = try makeRequest(settings: settings, path: "/api/openlist/random?count=\(count)\(suffix)", method: "GET", timeout: 20)
            let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
            return try decodeJSON([OpenListItem].self, data: data, response: resp)
        }
        var req = try makeRequest(settings: settings, path: "/api/openlist/random", method: "POST", timeout: 20)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["count": count, "exclude": exclude, "append": true])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON([OpenListItem].self, data: data, response: resp)
    }

    func fetchProgress(settings: HubSettings) async -> String {
        guard let req = try? makeRequest(settings: settings, path: "/api/openlist/progress", method: "GET", timeout: 10),
              let (data, resp) = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.defaultPriority) else {
            return ""
        }
        struct ProgResp: Codable { var cursor_id: String? }
        return (try? decodeJSON(ProgResp.self, data: data, response: resp))?.cursor_id ?? ""
    }

    func saveProgress(settings: HubSettings, cursorId: String) async {
        guard var req = try? makeRequest(settings: settings, path: "/api/openlist/progress", method: "POST", timeout: 10) else { return }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["cursor_id": cursorId])
        _ = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.lowPriority)
    }

    func deferItem(settings: HubSettings, id: String) async {
        guard !id.isEmpty, var req = try? makeRequest(settings: settings, path: "/api/openlist/defer", method: "POST", timeout: 10) else { return }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": id])
        _ = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.lowPriority)
    }

    func softDelete(settings: HubSettings, ids: [String]) async throws -> OpenListDeleteResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/delete", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListDeleteResponse.self, data: data, response: resp)
    }

    func fetchTrash(settings: HubSettings, countOnly: Bool = false) async throws -> OpenListTrashResponse {
        let suffix = countOnly ? "?count_only=1" : ""
        let req = try makeRequest(settings: settings, path: "/api/openlist/trash\(suffix)", method: "GET", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListTrashResponse.self, data: data, response: resp)
    }

    func restoreTrash(settings: HubSettings, ids: [String]) async throws -> OpenListRestoreResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/restore", method: "POST", timeout: 20)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListRestoreResponse.self, data: data, response: resp)
    }

    func purgeTrash(settings: HubSettings, ids: [String], all: Bool = false) async throws -> OpenListDeleteResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/purge", method: "POST", timeout: 60)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": all ? [] : ids, "all": all])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListDeleteResponse.self, data: data, response: resp)
    }

    func setTrashTTL(settings: HubSettings, minutes: Int) async throws {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/ttl", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["minutes": minutes])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "保存失败")
        }
    }

    func favorite(settings: HubSettings, id: String) async throws -> Int {
        var req = try makeRequest(settings: settings, path: "/api/openlist/favorite", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": id])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        struct FavResp: Codable { var ok: Bool?; var pending_favorites: Int? }
        let out = try decodeJSON(FavResp.self, data: data, response: resp)
        return out.pending_favorites ?? 0
    }

    func fetchFavorites(settings: HubSettings) async throws -> OpenListFavoritesResponse {
        let req = try makeRequest(settings: settings, path: "/api/openlist/favorites", method: "GET", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(OpenListFavoritesResponse.self, data: data, response: resp)
    }

    func retryFavorites(settings: HubSettings) async throws {
        let req = try makeRequest(settings: settings, path: "/api/openlist/favorites/retry", method: "POST", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "重试失败")
        }
    }

    func clearFavorites(settings: HubSettings, id: String? = nil) async throws -> Int {
        var req = try makeRequest(settings: settings, path: "/api/openlist/favorites/clear", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": id ?? ""])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        struct ClearResp: Codable { var ok: Bool?; var removed: Int? }
        let out = try decodeJSON(ClearResp.self, data: data, response: resp)
        return out.removed ?? 0
    }

    // MARK: - Explicit LAN / VPS Helpers for Deferred VPS-Favorite Auto-Download

    /// Downloads lossless original bytes directly from the LAN OpenListHub server (with ?path= fallback
    /// in case the LAN node hasn't indexed a newly-edited or newly-added path yet).
    func downloadOriginalFromLAN(lanBaseURL: String, fileId: String, remotePath: String) async throws -> (Data, String) {
        let base = HubSettings.normalizeURL(lanBaseURL)
        guard !base.isEmpty else { throw HubAPIError.invalidURL }
        var comps = URLComponents(string: base + "/api/openlist/media/\(fileId)")
        var qItems = [URLQueryItem(name: "mode", value: "original")]
        if !remotePath.isEmpty {
            qItems.append(URLQueryItem(name: "path", value: remotePath))
        }
        comps?.queryItems = qItems
        guard let url = comps?.url else { throw HubAPIError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 180
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, resp) = try await performDataRequest(req, using: lanSession, priority: URLSessionTask.defaultPriority)
        guard let http = resp as? HTTPURLResponse else {
            throw HubAPIError.invalidImage
        }
        if http.statusCode == 422 || http.value(forHTTPHeaderField: "X-Image-Corrupt") == "1" {
            throw HubAPIError.corruptImage(Self.extractDetail(from: data) ?? "网盘文件损坏，无法下载")
        }
        guard http.statusCode == 200 else {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "下载原图失败 (HTTP \(http.statusCode))")
        }
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? Self.sniffMIME(from: data)
        if let nonImgReason = HubAPIError.looksLikeNonImage(data, mime: mime) {
            throw HubAPIError.corruptImage(nonImgReason)
        }
        let validImage: Bool = await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
            return CGImageSourceGetCount(src) > 0
        }.value
        guard validImage else {
            throw HubAPIError.corruptImage("图片数据不完整或已损坏")
        }
        return (data, mime)
    }

    /// Removes the cloud file on 123Pan via LAN OpenListHub AFTER the app verified local storage.
    func removeCloudFileOnLAN(lanBaseURL: String, fileId: String, remotePath: String) async throws -> Bool {
        let base = HubSettings.normalizeURL(lanBaseURL)
        guard !base.isEmpty, let url = URL(string: base + "/api/openlist/remove-cloud") else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "id": fileId,
            "path": remotePath
        ])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.defaultPriority)
        struct RemoveResp: Codable { var ok: Bool?; var deleted: Bool?; var readonly: Bool? }
        let out = try decodeJSON(RemoveResp.self, data: data, response: resp)
        return out.ok == true
    }

    /// Best-effort fetch of pending_download tasks from VPS (recovers items if app crashed right after VPS favorite).
    func fetchPendingDownloadsFromVPS(vpsBaseURL: String, vpsToken: String) async -> [OpenListFavoriteTask] {
        let base = HubSettings.normalizeURL(vpsBaseURL)
        guard !base.isEmpty, let url = URL(string: base + "/api/openlist/favorites") else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        let tok = vpsToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty { req.setValue(tok, forHTTPHeaderField: "X-API-Token") }
        guard let (data, resp) = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.lowPriority),
              let parsed = try? decodeJSON(OpenListFavoritesResponse.self, data: data, response: resp) else {
            return []
        }
        return (parsed.items ?? []).filter { $0.status == "pending_download" }
    }

    /// Best-effort notification to VPS that pending_download items have finished downloading & deleting on LAN.
    func markDownloadedOnVPS(vpsBaseURL: String, vpsToken: String, ids: [String]) async {
        let base = HubSettings.normalizeURL(vpsBaseURL)
        guard !ids.isEmpty, !base.isEmpty, let url = URL(string: base + "/api/openlist/favorites/complete") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let tok = vpsToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty { req.setValue(tok, forHTTPHeaderField: "X-API-Token") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["ids": ids])
        _ = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.lowPriority)
    }

    func rotate(settings: HubSettings, id: String, angle: Int) async throws -> OpenListEditResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/rotate", method: "POST", timeout: 120)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": id, "angle": angle])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        let out = try decodeJSON(OpenListEditResponse.self, data: data, response: resp)
        bumpCacheBuster(for: id)
        if let nid = out.new_id { bumpCacheBuster(for: nid) }
        return out
    }

    func uploadEdited(settings: HubSettings, id: String, imageData: Data, filename: String, isPNG: Bool, saveAsNew: Bool) async throws -> OpenListEditResponse {
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = try makeRequest(settings: settings, path: "/api/openlist/edit", method: "POST", timeout: 150)
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("id", id)
        appendField("mode", saveAsNew ? "new" : "replace")

        let mime = isPNG ? "image/png" : "image/jpeg"
        let safeName = filename.replacingOccurrences(of: "\"", with: "_")
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        body.append(imageData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        let out = try decodeJSON(OpenListEditResponse.self, data: data, response: resp)
        bumpCacheBuster(for: id)
        if let nid = out.new_id { bumpCacheBuster(for: nid) }
        return out
    }

    // MARK: - LAN GPU AI Smart Matting for OpenList

    func mattingInit(settings: HubSettings, fileId: String) async throws -> MattingInitResponse {
        let req = try makeRequest(settings: settings, path: "/api/openlist/matting/init/\(fileId)", method: "POST", timeout: 120)
        let (data, resp) = try await performDataRequest(req, using: lanSession, priority: URLSessionTask.highPriority)
        return try decodeJSON(MattingInitResponse.self, data: data, response: resp)
    }

    func mattingSave(settings: HubSettings, sessionId: String, fileId: String, name: String, replaceOriginal: Bool, bgColor: String) async throws -> MattingSaveResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/matting/export", method: "POST", timeout: 120)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "session_id": sessionId,
            "asset_id": fileId,
            "action": replaceOriginal ? "replace" : "save_new",
            "name": name,
            "bg_color": bgColor
        ])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        let out = try decodeJSON(MattingSaveResponse.self, data: data, response: resp)
        bumpCacheBuster(for: fileId)
        if let nid = out.new_id { bumpCacheBuster(for: nid) }
        return out
    }

    func mattingRefine(settings: HubSettings, sessionId: String, mode: String, points: [CGPoint], radius: Double) async throws -> MattingStepResponse {
        var req = try makeRequest(settings: settings, path: "/api/matting/refine", method: "POST", timeout: 60)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let pts = points.map { ["x": Double($0.x), "y": Double($0.y)] }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "session_id": sessionId,
            "mode": mode,
            "points": pts,
            "radius": radius
        ])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        return try decodeJSON(MattingStepResponse.self, data: data, response: resp)
    }

    func mattingStep(settings: HubSettings, action: String, sessionId: String) async throws -> MattingStepResponse {
        var req = try makeRequest(settings: settings, path: "/api/matting/\(action)", method: "POST", timeout: 45)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["session_id": sessionId])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        return try decodeJSON(MattingStepResponse.self, data: data, response: resp)
    }

    func mattingExportPNG(settings: HubSettings, sessionId: String, fileId: String, name: String, bgColor: String) async throws -> Data {
        var req = try makeRequest(settings: settings, path: "/api/openlist/matting/export", method: "POST", timeout: 120)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "session_id": sessionId,
            "asset_id": fileId,
            "action": "download",
            "name": name,
            "bg_color": bgColor
        ])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw HubAPIError.httpError(code, Self.extractDetail(from: data) ?? "导出失败")
        }
        return data
    }

    func mattingClose(settings: HubSettings, sessionId: String) async {
        guard var req = try? makeRequest(settings: settings, path: "/api/matting/close", method: "POST", timeout: 10) else { return }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["session_id": sessionId])
        _ = try? await performDataRequest(req, using: lanSession)
    }

    // MARK: - 123Pan Token Auto-Sync Controls (Talks to Windows ImmichHub LAN or frp URL)

    private func windowsHubBaseURL(for settings: HubSettings) -> String {
        if settings.mode == .hubServer && !settings.activeResolvedURL.isEmpty {
            return HubSettings.normalizeURL(settings.activeResolvedURL)
        }
        let lan = HubSettings.normalizeURL(settings.hubLANURL)
        if !lan.isEmpty { return lan }
        return HubSettings.normalizeURL(settings.hubExternalURL)
    }

    func fetchTokenSyncStatus(settings: HubSettings) async throws -> OpenListTokenSyncStatus {
        let base = windowsHubBaseURL(for: settings)
        guard !base.isEmpty, let url = URL(string: base + "/api/openlist/token-sync/status") else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        return try decodeJSON(OpenListTokenSyncStatus.self, data: data, response: resp)
    }

    func setTokenSyncEnabled(settings: HubSettings, enabled: Bool) async throws -> OpenListTokenSyncStatus {
        let base = windowsHubBaseURL(for: settings)
        guard !base.isEmpty, let url = URL(string: base + "/api/openlist/token-sync/toggle") else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        struct ToggleResp: Codable { var ok: Bool?; var status: OpenListTokenSyncStatus? }
        let out = try decodeJSON(ToggleResp.self, data: data, response: resp)
        return out.status ?? OpenListTokenSyncStatus(enabled: enabled)
    }

    func triggerTokenSyncNow(settings: HubSettings, force: Bool = true) async throws -> OpenListTokenSyncResult {
        let base = windowsHubBaseURL(for: settings)
        guard !base.isEmpty, let url = URL(string: base + "/api/openlist/token-sync/now") else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["force": force])
        let (data, resp) = try await performDataRequest(req, using: lanSession)
        if let decoded = try? JSONDecoder().decode(OpenListTokenSyncResult.self, from: data) {
            return decoded
        }
        return try decodeJSON(OpenListTokenSyncResult.self, data: data, response: resp)
    }
}

/// Sliding-window prefetcher for OpenList browsing:
/// - In VPS preview mode: streams batches of up to 10 upcoming photos over ONE warm BBR TCP connection
///   via POST /api/openlist/media-batch (eliminating per-image cross-border RTT & TCP slow-start!) and pre-decodes
///   the nearest 6 upcoming photos straight into RAM for true 0ms swiping/screening.
/// - In LAN mode (or fallback): keeps bounded concurrent ?prefetch=1 downloads alive across swipes/deletes.
final class OpenListPrefetchWindow: @unchecked Sendable {
    private struct Item {
        let key: String
        let fileId: String
        let mode: String
        let settings: HubSettings
        let decodeToRAM: Bool
    }

    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]
    private var queue: [Item] = []
    private var desiredKeys: Set<String> = []
    private var maxConcurrent: Int = 2
    private var activeBaseURL: String = ""

    // VPS streaming batch state
    private var batchTask: Task<Void, Never>?
    private var batchOrderedIds: [String] = []
    private var batchMode: String = "preview"
    private var batchSettings: HubSettings?
    private var missCooldowns: [String: Date] = [:]
    private var batchUnsupportedBase: String = ""

    func update(ids: [String], mode: String, settings: HubSettings, maxConcurrent: Int) {
        let cap = max(1, min(6, maxConcurrent))
        let baseURL = settings.olNormalizedBaseURL
        let cleanIds = ids.filter { !$0.isEmpty }

        // Pre-warm RAM decode for the nearest 6 already-disk-cached upcoming photos -> 0ms instant swipe!
        // On LAN (2560px cap = ~14MB/img), 6 photos use ~84MB inside the 220MB originalCache -> ZERO self-eviction!
        let nearDecodeCount = 6
        for fid in cleanIds.prefix(nearDecodeCount) {
            if OpenListAPI.shared.isCachedLocally(fileId: fid, mode: mode) {
                OpenListAPI.shared.warmMemoryCacheFromDisk(fileId: fid, mode: mode)
            }
        }

        // VPS preview streaming batch path (10 photos per single warm TCP stream!)
        if settings.isOpenListVPS && mode == "preview" && !baseURL.isEmpty {
            var cancelSingles: [Task<Void, Never>] = []
            var cancelBatch: Task<Void, Never>? = nil
            lock.lock()
            let routeChanged = !activeBaseURL.isEmpty && activeBaseURL != baseURL
            if routeChanged {
                cancelSingles = Array(running.values)
                running.removeAll()
                queue.removeAll()
                cancelBatch = batchTask
                batchTask = nil
                missCooldowns.removeAll()
            }
            let useBatch = (batchUnsupportedBase != baseURL)
            if useBatch {
                self.activeBaseURL = baseURL
                self.batchOrderedIds = cleanIds
                self.batchMode = mode
                self.batchSettings = settings
                if batchTask == nil {
                    pumpBatchLocked()
                }
                lock.unlock()
                for t in cancelSingles { t.cancel() }
                cancelBatch?.cancel()
                return
            }
            lock.unlock()
            for t in cancelSingles { t.cancel() }
            cancelBatch?.cancel()
        }

        var desired = Set<String>()
        var nextQueue: [Item] = []
        for (idx, fid) in cleanIds.enumerated() {
            let k = "\(baseURL)|\(mode)|\(fid)"
            if desired.insert(k).inserted {
                if !OpenListAPI.shared.isCachedLocally(fileId: fid, mode: mode) {
                    // Two-tier LAN prefetch: nearest 6 decode straight into RAM; offsets 7..16 stream raw bytes to disk only!
                    let decodeNow = (mode != "original") || (idx < nearDecodeCount)
                    nextQueue.append(Item(key: k, fileId: fid, mode: mode, settings: settings, decodeToRAM: decodeNow))
                }
            }
        }

        var toCancel: [Task<Void, Never>] = []
        var cancelBatch: Task<Void, Never>? = nil
        lock.lock()
        let routeChanged = !activeBaseURL.isEmpty && activeBaseURL != baseURL
        if routeChanged {
            cancelBatch = batchTask
            batchTask = nil
        }
        self.activeBaseURL = baseURL
        self.maxConcurrent = cap
        self.desiredKeys = desired
        for (k, task) in running where routeChanged || !desired.contains(k) {
            toCancel.append(task)
            running.removeValue(forKey: k)
        }
        self.queue = nextQueue.filter { running[$0.key] == nil }
        pumpLocked()
        lock.unlock()

        cancelBatch?.cancel()
        for t in toCancel {
            t.cancel()
        }
    }

    func cancelAll() {
        lock.lock()
        let tasks = Array(running.values)
        let bt = batchTask
        running.removeAll()
        queue.removeAll()
        desiredKeys.removeAll()
        batchOrderedIds.removeAll()
        batchTask = nil
        lock.unlock()
        bt?.cancel()
        for t in tasks {
            t.cancel()
        }
    }

    private func pumpBatchLocked() {
        guard batchTask == nil, let st = batchSettings else { return }
        let now = Date()
        let mode = batchMode
        let baseURL = activeBaseURL
        let preDecodeIds = Set(batchOrderedIds.prefix(6))

        var chunk: [String] = []
        for fid in batchOrderedIds {
            if chunk.count >= 10 { break }
            if OpenListAPI.shared.isCachedLocally(fileId: fid, mode: mode) { continue }
            if let cd = missCooldowns[fid], cd > now { continue }
            if !chunk.contains(fid) {
                chunk.append(fid)
            }
        }
        guard !chunk.isEmpty else { return }

        batchTask = Task.detached(priority: .utility) { [weak self] in
            let res = await OpenListAPI.shared.streamMediaBatch(
                settings: st,
                ids: chunk,
                mode: mode,
                preDecodeIds: preDecodeIds
            )
            self?.onBatchFinished(baseURL: baseURL, requested: chunk, res: res)
        }
    }

    private func onBatchFinished(baseURL: String, requested: [String], res: (supported: Bool, received: Set<String>, missed: Set<String>)) {
        let shouldBackoff: Bool
        lock.lock()
        batchTask = nil
        if activeBaseURL != baseURL {
            lock.unlock()
            return
        }
        if !res.supported {
            batchUnsupportedBase = baseURL
            let ids = batchOrderedIds
            let mode = batchMode
            let st = batchSettings
            lock.unlock()
            if let st { update(ids: ids, mode: mode, settings: st, maxConcurrent: 3) }
            return
        }
        let now = Date()
        for mid in res.missed {
            missCooldowns[mid] = now.addingTimeInterval(8.0)
        }
        if missCooldowns.count > 400 {
            missCooldowns = missCooldowns.filter { $0.value > now }
        }
        // If batch completed with 0 received and 0 missed (transient network error), pause 1.2s before next wave
        shouldBackoff = res.received.isEmpty && res.missed.isEmpty
        if !shouldBackoff {
            pumpBatchLocked()
        }
        lock.unlock()

        if shouldBackoff {
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self else { return }
                self.lock.lock()
                if self.activeBaseURL == baseURL && self.batchTask == nil {
                    self.pumpBatchLocked()
                }
                self.lock.unlock()
            }
        }
    }

    private func pumpLocked() {
        while running.count < maxConcurrent && !queue.isEmpty {
            let next = queue.removeFirst()
            guard desiredKeys.contains(next.key), running[next.key] == nil else { continue }
            if OpenListAPI.shared.isCachedLocally(fileId: next.fileId, mode: next.mode) {
                continue
            }
            let task = Task.detached(priority: .utility) { [weak self] in
                if next.decodeToRAM {
                    _ = try? await OpenListAPI.shared.fetchImage(
                        settings: next.settings,
                        fileId: next.fileId,
                        mode: next.mode,
                        highPriority: false,
                        deferIfMiss: false,
                        prefetch: true
                    )
                } else {
                    await OpenListAPI.shared.prefetchRawToDiskOnly(
                        settings: next.settings,
                        fileId: next.fileId,
                        mode: next.mode
                    )
                }
                self?.onTaskFinished(key: next.key)
            }
            running[next.key] = task
        }
    }

    private func onTaskFinished(key: String) {
        lock.lock()
        running.removeValue(forKey: key)
        pumpLocked()
        lock.unlock()
    }
}
