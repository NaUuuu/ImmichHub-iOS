import Foundation
import UIKit
import ImageIO

enum HubAPIError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case invalidImage
    case corruptImage(String)
    case warmingDeferred
    case missingAPIKey

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "服务器地址无效，请在设置中检查"
        case .httpError(let code, let msg): return "HTTP \(code): \(msg)"
        case .invalidImage: return "无法解析图片数据"
        case .corruptImage(let reason): return reason.isEmpty ? "非有效图片文件（可能已损坏）" : reason
        case .warmingDeferred: return "服务端正在缓存此图"
        case .missingAPIKey: return "直连模式需要填写 Immich API Key"
        }
    }

    static func looksLikeNonImage(_ data: Data, mime: String? = nil) -> String? {
        if data.count < 16 {
            return "文件过小或为空（\(data.count) 字节），并非有效图片"
        }
        if let m = mime?.lowercased(), (m.contains("application/json") || m.contains("text/html") || m.contains("text/plain") || m.contains("application/xml")) {
            return "文件内容为文本/网页（\(m)），并非有效图片"
        }
        let sample = data.prefix(64)
        var bytes = [UInt8](sample)
        // Strip UTF-8 BOM
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }
        while let first = bytes.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            bytes.removeFirst()
        }
        guard !bytes.isEmpty else { return "文件内容为空，并非有效图片" }
        let prefixStr = String(bytes: bytes.prefix(20), encoding: .utf8)?.lowercased() ?? ""
        if prefixStr.hasPrefix("{") || prefixStr.hasPrefix("[") {
            return "文件内容为 JSON 文本，并非有效图片"
        }
        if prefixStr.hasPrefix("<!doctype") || prefixStr.hasPrefix("<html") || prefixStr.hasPrefix("<?xml") || prefixStr.hasPrefix("<error") {
            return "文件内容为 HTML/XML 网页，并非有效图片"
        }
        return nil
    }
}

final class HubAPI: @unchecked Sendable {
    static let shared = HubAPI()

    private final class InFlightEntry: @unchecked Sendable {
        let task: Task<UIImage, Error>
        var waiters: Int = 0
        init(task: Task<UIImage, Error>) { self.task = task }
    }

    private final class RawOrigBox: NSObject {
        let data: Data
        let mime: String
        init(data: Data, mime: String) {
            self.data = data
            self.mime = mime
        }
    }

    private let session: URLSession
    private let wanSession: URLSession
    private let apiSession: URLSession
    private let classifyCacheLock = NSLock()
    private var _cachedClassifyCategories: [ClassifyCategoryItem] = []

    var cachedClassifyCategories: [ClassifyCategoryItem] {
        classifyCacheLock.lock()
        defer { classifyCacheLock.unlock() }
        return _cachedClassifyCategories
    }

    private func setCachedClassifyCategories(_ items: [ClassifyCategoryItem]) {
        classifyCacheLock.lock()
        _cachedClassifyCategories = items
        classifyCacheLock.unlock()
    }
    private let imageCache = NSCache<NSString, UIImage>()
    private let originalCache = NSCache<NSString, UIImage>()
    private let rawOrigCache = NSCache<NSString, RawOrigBox>()
    private var cacheBusters: [String: String] = [:]
    private let busterLock = NSLock()
    private var inFlight: [String: InFlightEntry] = [:]
    private let inFlightLock = NSLock()

    // Persistent cross-route disk cache (keyed by assetId+kind+variant, shared between LAN and WAN!)
    private let diskCacheDir: URL
    private let diskQueue = DispatchQueue(label: "com.immichhub.diskcache", qos: .utility)
    private var diskWriteCounter = 0
    private let diskCacheMaxBytes: Int64 = 200 * 1024 * 1024
    private let diskCacheTargetBytes: Int64 = 140 * 1024 * 1024

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 120
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.waitsForConnectivity = true
        cfg.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024)
        self.session = URLSession(configuration: cfg)

        // Dedicated WAN session: 6 concurrent connections with 10s request timeout so dead mobile/frp sockets fail fast!
        let wanCfg = URLSessionConfiguration.default
        wanCfg.timeoutIntervalForRequest = 10
        wanCfg.timeoutIntervalForResource = 35
        wanCfg.httpMaximumConnectionsPerHost = 6
        wanCfg.waitsForConnectivity = true
        wanCfg.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 32 * 1024 * 1024)
        self.wanSession = URLSession(configuration: wanCfg)

        // Dedicated lightweight JSON API session: never queued behind large 4K image downloads or neighbor prefetches!
        let apiCfg = URLSessionConfiguration.ephemeral
        apiCfg.timeoutIntervalForRequest = 12
        apiCfg.timeoutIntervalForResource = 30
        apiCfg.httpMaximumConnectionsPerHost = 6
        apiCfg.waitsForConnectivity = true
        self.apiSession = URLSession(configuration: apiCfg)

        imageCache.countLimit = 280
        imageCache.totalCostLimit = 64 * 1024 * 1024
        originalCache.countLimit = 14
        originalCache.totalCostLimit = 180 * 1024 * 1024
        rawOrigCache.countLimit = 6
        rawOrigCache.totalCostLimit = 64 * 1024 * 1024

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("ImmichHubImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDir = dir
    }

    private func activeSession(for settings: HubSettings) -> URLSession {
        settings.isExternalDataSaver ? wanSession : session
    }

    /// Executes a URLRequest with explicit task priority and instant socket cancellation when the Swift Task cancels.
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

    func bumpCacheBuster(for id: String) {
        busterLock.lock()
        cacheBusters[id] = String(Int(Date().timeIntervalSince1970 * 1000))
        busterLock.unlock()
        // Only evict disk cache entries for this specific asset; keep all other cached photos intact!
        let safeId = Self.sanitizeFilename(id)
        diskQueue.async { [diskCacheDir] in
            guard let files = try? FileManager.default.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: nil) else { return }
            let suffix = "_\(safeId).img"
            for url in files where url.lastPathComponent.hasSuffix(suffix) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func cacheBuster(for id: String) -> String {
        busterLock.lock()
        defer { busterLock.unlock() }
        return cacheBusters[id] ?? ""
    }

    func clearImageCache() {
        imageCache.removeAllObjects()
        originalCache.removeAllObjects()
        rawOrigCache.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
        wanSession.configuration.urlCache?.removeAllCachedResponses()
        diskQueue.async { [diskCacheDir] in
            if let files = try? FileManager.default.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: nil) {
                for url in files {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private static func sanitizeFilename(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    private func variantFor(settings: HubSettings, kind: String) -> String {
        if kind == "preview" {
            if settings.isHubExternalWAN && settings.wanQuality != .raw {
                return settings.wanQuality.queryValue
            }
            return "raw"
        }
        return "v"
    }

    /// Candidate (kind, variant) keys that satisfy or exceed the requested quality without extra network traffic.
    private func reusableCacheCandidates(settings: HubSettings, kind: String) -> [(String, String)] {
        if kind == "original" {
            return [("original", "v")]
        }
        if kind == "thumb" {
            return [("thumb", "v")]
        }
        let reqVariant = variantFor(settings: settings, kind: "preview")
        switch reqVariant {
        case "eco":
            return [("original", "v"), ("preview", "raw"), ("preview", "balanced"), ("preview", "fast"), ("preview", "eco")]
        case "fast":
            return [("original", "v"), ("preview", "raw"), ("preview", "balanced"), ("preview", "fast")]
        case "balanced":
            return [("original", "v"), ("preview", "raw"), ("preview", "balanced")]
        default:
            return [("original", "v"), ("preview", "raw")]
        }
    }

    private func memCacheKey(kind: String, variant: String, assetId: String, buster: String) -> NSString {
        "\(kind)|\(variant)|\(assetId)|\(buster)" as NSString
    }

    private func diskFileURL(kind: String, variant: String, assetId: String) -> URL {
        let name = "\(kind)_\(variant)_\(Self.sanitizeFilename(assetId)).img"
        return diskCacheDir.appendingPathComponent(name)
    }

    private func readDiskCache(kind: String, variant: String, assetId: String) -> Data? {
        let url = diskFileURL(kind: kind, variant: variant, assetId: assetId)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        // Touch mtime asynchronously for LRU tracking
        diskQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    private func writeDiskCache(data: Data, kind: String, variant: String, assetId: String) {
        // Persist thumbs and previews (skip giant raw originals to keep disk footprint lean)
        guard kind == "thumb" || kind == "preview", !data.isEmpty, data.count <= 4 * 1024 * 1024 else { return }
        let url = diskFileURL(kind: kind, variant: variant, assetId: assetId)
        diskQueue.async { [weak self] in
            try? data.write(to: url, options: .atomic)
            guard let self = self else { return }
            self.diskWriteCounter += 1
            if self.diskWriteCounter >= 30 {
                self.diskWriteCounter = 0
                self.pruneDiskCacheIfNeeded()
            }
        }
    }

    private func pruneDiskCacheIfNeeded() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: keys) else { return }
        var entries: [(URL, Int64, Date)] = []
        var totalBytes: Int64 = 0
        for f in files {
            guard let vals = try? f.resourceValues(forKeys: Set(keys)),
                  let sz = vals.fileSize else { continue }
            let sz64 = Int64(sz)
            totalBytes += sz64
            entries.append((f, sz64, vals.contentModificationDate ?? .distantPast))
        }
        guard totalBytes > diskCacheMaxBytes else { return }
        entries.sort { $0.2 < $1.2 } // Oldest first
        for (url, sz, _) in entries {
            try? FileManager.default.removeItem(at: url)
            totalBytes -= sz
            if totalBytes <= diskCacheTargetBytes { break }
        }
    }

    func cachedImage(settings: HubSettings, assetId: String, kind: String) -> UIImage? {
        let buster = cacheBuster(for: assetId)
        for (ckind, cvar) in reusableCacheCandidates(settings: settings, kind: kind) {
            let key = memCacheKey(kind: ckind, variant: cvar, assetId: assetId, buster: buster)
            if ckind == "original" {
                if let img = originalCache.object(forKey: key) { return img }
            } else {
                if let img = imageCache.object(forKey: key) { return img }
            }
        }
        return nil
    }

    private func makeRequest(settings: HubSettings, path: String, method: String = "GET", jsonBody: [String: Any]? = nil, accept: String = "application/json") throws -> URLRequest {
        let base = settings.normalizedBaseURL
        guard !base.isEmpty, let url = URL(string: base + path) else {
            throw HubAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if settings.mode == .directImmich {
            let key = settings.directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty { throw HubAPIError.missingAPIKey }
            req.setValue(key, forHTTPHeaderField: "x-api-key")
        }
        if let body = jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    // MARK: - Random Assets (Unified Persisted Feed + Immich Infinite Stream Mode)
    func fetchRandom(settings: HubSettings, forceRefresh: Bool = false) async throws -> [AssetItem] {
        if settings.mode == .hubServer {
            let suffix = forceRefresh ? "&refresh=1" : ""
            let req = try makeRequest(settings: settings, path: "/api/random?count=\(settings.randomCount)\(suffix)")
            let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
            try validateHTTP(resp, data)
            return try JSONDecoder().decode([AssetItem].self, from: data)
        } else {
            let sess = activeSession(for: settings)
            let req = try makeRequest(
                settings: settings,
                path: "/api/search/random",
                method: "POST",
                jsonBody: ["size": settings.randomCount, "type": "IMAGE", "withExif": false]
            )
            let (data, resp) = try await performDataRequest(req, using: sess, priority: URLSessionTask.highPriority)
            try validateHTTP(resp, data)
            return parseImmichAssetArray(data)
        }
    }

    func fetchMoreRandom(settings: HubSettings, count: Int = 12, exclude: [String] = [], maxKeep: Int? = nil) async throws -> [AssetItem] {
        guard settings.mode == .hubServer else { return [] }
        let keep = max(10, maxKeep ?? settings.randomCount)
        let req = try makeRequest(
            settings: settings,
            path: "/api/random/more",
            method: "POST",
            jsonBody: ["count": count, "max_keep": keep, "exclude": exclude]
        )
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode([AssetItem].self, from: data)
    }

    func fetchImmichStreamMode(settings: HubSettings) async throws -> Bool {
        struct Resp: Codable { var enabled: Bool }
        guard settings.mode == .hubServer else { return false }
        let req = try makeRequest(settings: settings, path: "/api/random/stream-mode")
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(Resp.self, from: data).enabled
    }

    func fetchImmichProgress(settings: HubSettings) async throws -> (cursorId: String, streamMode: Bool) {
        struct Resp: Codable { var cursor_id: String?; var stream_mode: Bool? }
        guard settings.mode == .hubServer else { return ("", false) }
        let req = try makeRequest(settings: settings, path: "/api/random/progress")
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        let out = try JSONDecoder().decode(Resp.self, from: data)
        return (out.cursor_id ?? "", out.stream_mode ?? false)
    }

    func saveImmichProgress(settings: HubSettings, cursorId: String) async {
        guard settings.mode == .hubServer else { return }
        guard let req = try? makeRequest(settings: settings, path: "/api/random/progress", method: "POST", jsonBody: ["cursor_id": cursorId]) else { return }
        _ = try? await performDataRequest(req, using: apiSession, priority: URLSessionTask.lowPriority)
    }

    func setImmichStreamMode(settings: HubSettings, enabled: Bool) async throws {
        guard settings.mode == .hubServer else { return }
        let req = try makeRequest(
            settings: settings,
            path: "/api/random/stream-mode",
            method: "POST",
            jsonBody: ["enabled": enabled]
        )
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    // MARK: - Smart Classification & Synced Category Filtering (Dedicated Fast apiSession)
    func fetchClassifyStatus(settings: HubSettings) async throws -> ClassifyStatusResponse {
        let req = try makeRequest(settings: settings, path: "/api/classify/status")
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        let decoded = try JSONDecoder().decode(ClassifyStatusResponse.self, from: data)
        if !decoded.categories.isEmpty {
            setCachedClassifyCategories(decoded.categories)
        }
        return decoded
    }

    func updateClassifyFilter(settings: HubSettings, include: [String], exclude: [String], matchMode: String = "smart") async throws -> ClassifyFilterUpdateResponse {
        let req = try makeRequest(
            settings: settings,
            path: "/api/classify/filter",
            method: "POST",
            jsonBody: ["include": include, "exclude": exclude, "match_mode": matchMode]
        )
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(ClassifyFilterUpdateResponse.self, from: data)
    }

    func previewClassifyFilter(settings: HubSettings, include: [String], exclude: [String], matchMode: String = "smart") async throws -> Int {
        struct PreviewResp: Codable { var match_count: Int }
        let req = try makeRequest(
            settings: settings,
            path: "/api/classify/filter/preview",
            method: "POST",
            jsonBody: ["include": include, "exclude": exclude, "match_mode": matchMode]
        )
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(PreviewResp.self, from: data).match_count
    }

    func updateClassifySettings(settings: HubSettings, syncImmichTags: Bool? = nil, enableDynamic: Bool? = nil, autoClassifyNew: Bool? = nil) async throws {
        var body: [String: Any] = [:]
        if let v = syncImmichTags { body["sync_immich_tags"] = v }
        if let v = enableDynamic { body["enable_dynamic"] = v }
        if let v = autoClassifyNew { body["auto_classify_new"] = v }
        let req = try makeRequest(settings: settings, path: "/api/classify/settings", method: "POST", jsonBody: body)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    func toggleClassifyCategory(settings: HubSettings, id: String, enabled: Bool) async throws {
        let req = try makeRequest(settings: settings, path: "/api/classify/category/toggle", method: "POST", jsonBody: ["id": id, "enabled": enabled])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    func startClassifyScan(settings: HubSettings, mode: String = "incremental", limit: Int = 0) async throws {
        var body: [String: Any] = ["mode": mode]
        if limit > 0 { body["limit"] = limit }
        let req = try makeRequest(settings: settings, path: "/api/classify/scan/start", method: "POST", jsonBody: body)
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    func pauseClassifyScan(settings: HubSettings) async throws {
        let req = try makeRequest(settings: settings, path: "/api/classify/scan/pause", method: "POST", jsonBody: [:])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    func syncClassifyImmichTags(settings: HubSettings, forceAll: Bool = true) async throws {
        let req = try makeRequest(settings: settings, path: "/api/classify/sync-tags", method: "POST", jsonBody: ["force_all": forceAll])
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
    }

    func fetchAssetCategories(settings: HubSettings, assetId: String) async throws -> AssetClassifyInfo {
        let req = try makeRequest(settings: settings, path: "/api/classify/asset/\(assetId)")
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(AssetClassifyInfo.self, from: data)
    }

    func updateAssetCategories(settings: HubSettings, assetId: String, categories: [String], lock: Bool = true) async throws -> AssetClassifyInfo {
        let req = try makeRequest(
            settings: settings,
            path: "/api/classify/asset/\(assetId)",
            method: "POST",
            jsonBody: ["categories": categories, "lock": lock]
        )
        let (data, resp) = try await performDataRequest(req, using: apiSession, priority: URLSessionTask.highPriority)
        try validateHTTP(resp, data)
        let out = try JSONDecoder().decode(AssetClassifyUpdateResponse.self, from: data)
        return out.info
    }

    // MARK: - Image Fetching (Cross-Route Disk Cache + Cancellation-Aware Coalescing + Priority)
    func fetchImage(settings: HubSettings, assetId: String, kind: String, highPriority: Bool = false) async throws -> UIImage {
        // 1. Memory cache hit (including higher-quality cached tier promotion)
        if let cached = cachedImage(settings: settings, assetId: assetId, kind: kind) {
            return cached
        }

        let buster = cacheBuster(for: assetId)
        let variant = variantFor(settings: settings, kind: kind)
        let maxPixelSize: Int
        switch kind {
        case "thumb": maxPixelSize = 720
        case "preview": maxPixelSize = 2048
        default: maxPixelSize = 2560 // 2.5K Retina viewing cap: 2.25x less RAM & 2x faster decode, fits 10-12 originals in RAM!
        }

        // 2. Persistent cross-route disk cache hit (0 bytes network traffic, works across LAN <-> WAN & restarts!)
        if buster.isEmpty && (kind == "thumb" || kind == "preview") {
            let candidates = reusableCacheCandidates(settings: settings, kind: kind)
            for (ckind, cvar) in candidates where ckind == "thumb" || ckind == "preview" {
                if let diskData = readDiskCache(kind: ckind, variant: cvar, assetId: assetId),
                   let img = await Self.decodeImageOffThread(data: diskData, maxPixelSize: maxPixelSize) {
                    let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
                    let key = memCacheKey(kind: ckind, variant: cvar, assetId: assetId, buster: buster)
                    imageCache.setObject(img, forKey: key, cost: cost)
                    return img
                }
            }
        }

        // 3. Cancellation-aware coalescing: if all waiters cancel (fast scroll/swipe), cancel the network download immediately!
        let keyStr = "\(kind)|\(variant)|\(assetId)|\(buster)"
        let cacheKey = keyStr as NSString
        let reqPriority: Float = highPriority ? 0.92 : (kind == "thumb" ? 0.45 : 0.75)

        inFlightLock.lock()
        let entry: InFlightEntry
        if let existing = inFlight[keyStr] {
            existing.waiters += 1
            entry = existing
        } else {
            let task = Task<UIImage, Error> {
                defer {
                    self.inFlightLock.lock()
                    self.inFlight.removeValue(forKey: keyStr)
                    self.inFlightLock.unlock()
                }
                var lastErr: Error = HubAPIError.invalidImage
                for attempt in 0..<2 {
                    if Task.isCancelled { throw CancellationError() }
                    let (data, mime) = try await self.fetchImageData(settings: settings, assetId: assetId, kind: kind, priority: reqPriority)
                    if Task.isCancelled { throw CancellationError() }
                    if let nonImgReason = HubAPIError.looksLikeNonImage(data, mime: mime) {
                        throw HubAPIError.corruptImage(nonImgReason)
                    }
                    if let img = await Self.decodeImageOffThread(data: data, maxPixelSize: maxPixelSize) {
                        let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
                        if kind == "original" {
                            self.originalCache.setObject(img, forKey: cacheKey, cost: cost)
                            let rk = "\(assetId)|\(buster)" as NSString
                            self.rawOrigCache.setObject(RawOrigBox(data: data, mime: mime), forKey: rk, cost: data.count)
                        } else {
                            self.imageCache.setObject(img, forKey: cacheKey, cost: cost)
                            self.writeDiskCache(data: data, kind: kind, variant: variant, assetId: assetId)
                        }
                        return img
                    }
                    // If server returned a small/complete payload that CoreGraphics cannot decode, treat as corrupt!
                    if data.count < 64 * 1024 {
                        throw HubAPIError.corruptImage("图片数据损坏，系统无法解析")
                    }
                    lastErr = HubAPIError.invalidImage
                    if attempt == 0 && !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
                throw lastErr
            }
            let created = InFlightEntry(task: task)
            created.waiters = 1
            inFlight[keyStr] = created
            entry = created
        }
        inFlightLock.unlock()

        final class ReleaseOnce: @unchecked Sendable {
            let lock = NSLock()
            var released = false
        }
        let releaseGuard = ReleaseOnce()
        let releaseWaiter: @Sendable () -> Void = {
            releaseGuard.lock.lock()
            let shouldRelease = !releaseGuard.released
            releaseGuard.released = true
            releaseGuard.lock.unlock()
            guard shouldRelease else { return }

            self.inFlightLock.lock()
            entry.waiters -= 1
            let shouldCancel = entry.waiters <= 0
            if shouldCancel && self.inFlight[keyStr] === entry {
                self.inFlight.removeValue(forKey: keyStr)
            }
            self.inFlightLock.unlock()
            if shouldCancel {
                entry.task.cancel()
            }
        }

        return try await withTaskCancellationHandler {
            defer { releaseWaiter() }
            return try await entry.task.value
        } onCancel: {
            releaseWaiter()
        }
    }

    func hasCachedOriginalData(for assetId: String) -> Bool {
        let rk = "\(assetId)|\(cacheBuster(for: assetId))" as NSString
        return rawOrigCache.object(forKey: rk) != nil
    }

    /// Fetches full unscaled original image (for lossless Crop/Edit) decoded off the main thread.
    /// Reuses cached raw original bytes when already viewed on LAN (0 duplicate network download!).
    func fetchRawOriginalImage(settings: HubSettings, assetId: String) async throws -> UIImage {
        let (data, _) = try await fetchImageData(settings: settings, assetId: assetId, kind: "original", priority: URLSessionTask.highPriority)
        guard let img = await Self.decodeImageOffThread(data: data, maxPixelSize: 0) else {
            throw HubAPIError.invalidImage
        }
        return img
    }

    /// Silently warms cache for adjacent slides in the background (LAN ONLY — never called on WAN!).
    func prefetchImage(settings: HubSettings, assetId: String, kind: String) {
        if settings.isExternalDataSaver { return }
        if cachedImage(settings: settings, assetId: assetId, kind: kind) != nil { return }
        Task.detached(priority: .utility) {
            _ = try? await HubAPI.shared.fetchImage(settings: settings, assetId: assetId, kind: kind, highPriority: false)
        }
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
            // Force bitmap decompression on this background thread so main UI thread never freezes!
            return raw.preparingForDisplay() ?? raw
        }.value
    }

    func fetchImageData(settings: HubSettings, assetId: String, kind: String, priority: Float = URLSessionTask.defaultPriority) async throws -> (Data, String) {
        let buster = cacheBuster(for: assetId)
        if kind == "original" {
            let rk = "\(assetId)|\(buster)" as NSString
            if let hit = rawOrigCache.object(forKey: rk) {
                return (hit.data, hit.mime)
            }
        }
        let q = buster.isEmpty ? "" : (kind == "thumb" || kind == "preview" ? "&t=\(buster)" : "?t=\(buster)")

        let path: String
        if settings.mode == .hubServer {
            var qParts: [String] = []
            if settings.isHubExternalWAN {
                if kind == "thumb" {
                    qParts.append("wan=1")
                } else if kind == "preview" && settings.wanQuality != .raw {
                    qParts.append("wan=\(settings.wanQuality.queryValue)")
                }
            }
            if !buster.isEmpty {
                qParts.append("t=\(buster)")
            }
            let qs = qParts.isEmpty ? "" : "?" + qParts.joined(separator: "&")
            switch kind {
            case "thumb": path = "/api/thumb/\(assetId)\(qs)"
            case "preview": path = "/api/preview/\(assetId)\(qs)"
            default: path = "/api/original/\(assetId)\(qs)"
            }
        } else {
            switch kind {
            case "thumb": path = "/api/assets/\(assetId)/thumbnail?size=thumbnail\(q)"
            case "preview": path = "/api/assets/\(assetId)/thumbnail?size=preview\(q)"
            default: path = "/api/assets/\(assetId)/original\(q)"
            }
        }

        let sess = activeSession(for: settings)
        let maxAttempts = settings.isExternalDataSaver ? 2 : 3
        var lastError: Error = HubAPIError.invalidImage
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { throw CancellationError() }
            do {
                var req = try makeRequest(settings: settings, path: path, accept: "image/*,*/*")
                let useFreshWANSocket = (settings.isExternalDataSaver && attempt > 0)
                var activeSess = sess
                var tempSess: URLSession? = nil
                if useFreshWANSocket {
                    let eCfg = URLSessionConfiguration.ephemeral
                    eCfg.timeoutIntervalForRequest = 8.0
                    eCfg.timeoutIntervalForResource = 16.0
                    eCfg.waitsForConnectivity = false
                    let es = URLSession(configuration: eCfg)
                    tempSess = es
                    activeSess = es
                    req.timeoutInterval = 8.0
                    req.setValue("close", forHTTPHeaderField: "Connection")
                }
                defer { tempSess?.finishTasksAndInvalidate() }

                let (data, resp) = try await performDataRequest(req, using: activeSess, priority: priority)
                try validateHTTP(resp, data)
                if data.isEmpty {
                    throw HubAPIError.invalidImage
                }
                let mime = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
                if kind == "original" {
                    let rk = "\(assetId)|\(buster)" as NSString
                    rawOrigCache.setObject(RawOrigBox(data: data, mime: mime), forKey: rk, cost: data.count)
                }
                return (data, mime)
            } catch {
                lastError = error
                if Task.isCancelled { throw error }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
                if case HubAPIError.corruptImage = error {
                    throw error
                }
                if case HubAPIError.httpError(let code, _) = error, code >= 400 && code < 500 {
                    throw error
                }
                if attempt < maxAttempts - 1 {
                    let delayMs: UInt64 = attempt == 0 ? 250 : 650
                    try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
                }
            }
        }
        throw lastError
    }

    // MARK: - Direct Browse-Mode Rotate (Acts on Immich Original!)
    func rotateOriginal(settings: HubSettings, assetId: String, angle: Int) async throws -> String {
        if settings.mode == .hubServer {
            let req = try makeRequest(settings: settings, path: "/api/rotate/\(assetId)?angle=\(angle)", method: "POST")
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
            let parsed = try JSONDecoder().decode(RotateResponse.self, from: data)
            let newId = parsed.new_id ?? assetId
            bumpCacheBuster(for: newId)
            return newId
        } else {
            // Direct Immich mode: download original, rotate pixels cleanly, upload + copyAsset + delete old
            let (origData, mime) = try await fetchImageData(settings: settings, assetId: assetId, kind: "original")
            guard let uiImg = UIImage(data: origData) else { throw HubAPIError.invalidImage }
            let rotated = uiImg.rotatedByDegrees(CGFloat(angle))
            let isPNG = mime.lowercased().contains("png")
            guard let outData = isPNG ? rotated.pngData() : rotated.jpegData(compressionQuality: 0.95) else {
                throw HubAPIError.invalidImage
            }
            return try await replaceAssetDirect(settings: settings, oldId: assetId, imageData: outData, isPNG: isPNG)
        }
    }

    // MARK: - Save Edited / Cropped Original
    func saveEditedOriginal(settings: HubSettings, assetId: String, imageData: Data, isPNG: Bool = false, saveAsNew: Bool = false) async throws -> String {
        if settings.mode == .hubServer {
            let modeQ = saveAsNew ? "?mode=new" : "?mode=replace"
            var req = try makeRequest(settings: settings, path: "/api/edit/\(assetId)\(modeQ)", method: "POST")
            req.setValue(isPNG ? "image/png" : "image/jpeg", forHTTPHeaderField: "Content-Type")
            req.httpBody = imageData
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
            let parsed = try JSONDecoder().decode(RotateResponse.self, from: data)
            let newId = parsed.new_id ?? assetId
            bumpCacheBuster(for: newId)
            return newId
        } else {
            return try await replaceAssetDirect(settings: settings, oldId: assetId, imageData: imageData, isPNG: isPNG, deleteOld: !saveAsNew)
        }
    }

    private func replaceAssetDirect(settings: HubSettings, oldId: String, imageData: Data, isPNG: Bool, deleteOld: Bool = true) async throws -> String {
        // Fetch metadata first
        var origName = "\(oldId).jpg"
        var createdAt = ISO8601DateFormatter().string(from: Date())
        var isFav = false
        var deviceId = "immichhub-ios"
        if let metaReq = try? makeRequest(settings: settings, path: "/api/assets/\(oldId)"),
           let (metaData, metaResp) = try? await session.data(for: metaReq),
           (metaResp as? HTTPURLResponse)?.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
            if let n = obj["originalFileName"] as? String, !n.isEmpty { origName = n }
            if let c = obj["fileCreatedAt"] as? String, !c.isEmpty { createdAt = c }
            if let f = obj["isFavorite"] as? Bool { isFav = f }
            if let d = obj["deviceId"] as? String, !d.isEmpty { deviceId = d }
        }

        let ext = isPNG ? "png" : "jpg"
        let stem = (origName as NSString).deletingPathExtension
        let uploadName = "\(stem).\(ext)"
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        addField("deviceAssetId", "ios-edit-\(oldId)-\(Int(Date().timeIntervalSince1970 * 1000))")
        addField("deviceId", deviceId)
        addField("fileCreatedAt", createdAt)
        addField("fileModifiedAt", ISO8601DateFormatter().string(from: Date()))
        addField("isFavorite", isFav ? "true" : "false")

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(uploadName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(isPNG ? "image/png" : "image/jpeg")\r\n\r\n".data(using: .utf8)!)
        body.append(imageData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var upReq = try makeRequest(settings: settings, path: "/api/assets", method: "POST")
        upReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        upReq.httpBody = body
        let (upData, upResp) = try await session.data(for: upReq)
        try validateHTTP(upResp, upData)

        let upObj = (try? JSONSerialization.jsonObject(with: upData) as? [String: Any]) ?? [:]
        let newId = (upObj["id"] as? String) ?? oldId

        if newId != oldId {
            // Copy albums / favorites / stack via Immich v2/v3 PUT /api/assets/copy
            let copyReq = try makeRequest(settings: settings, path: "/api/assets/copy", method: "PUT", jsonBody: [
                "sourceId": oldId,
                "targetId": newId,
                "albums": true,
                "favorite": true,
                "sharedLinks": true,
                "sidecar": true,
                "stack": true
            ])
            _ = try? await session.data(for: copyReq)

            if deleteOld {
                let delReq = try makeRequest(settings: settings, path: "/api/assets", method: "DELETE", jsonBody: [
                    "ids": [oldId],
                    "force": false
                ])
                _ = try? await session.data(for: delReq)
            }
        }
        bumpCacheBuster(for: newId)
        return newId
    }

    // MARK: - Delete Asset
    func deleteAsset(settings: HubSettings, assetId: String) async throws {
        if settings.mode == .hubServer {
            let req = try makeRequest(settings: settings, path: "/api/asset/\(assetId)", method: "DELETE")
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
        } else {
            let req = try makeRequest(settings: settings, path: "/api/assets", method: "DELETE", jsonBody: [
                "ids": [assetId],
                "force": false
            ])
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
        }
    }

    // MARK: - Recently Deleted / Trash (Sorted by deletion time descending, newest first)
    func fetchTrash(settings: HubSettings, page: Int = 1, size: Int = 100) async throws -> TrashResponse {
        if settings.mode == .hubServer {
            let extra = (page == 1 && size == 1) ? "&count_only=1" : ""
            let req = try makeRequest(settings: settings, path: "/api/trash?page=\(page)&size=\(size)\(extra)")
            let (data, resp) = try await activeSession(for: settings).data(for: req)
            try validateHTTP(resp, data)
            return try JSONDecoder().decode(TrashResponse.self, from: data)
        } else {
            var allItems: [AssetItem] = []
            let batch = 1000
            for fetchPage in 1...10 {
                let req = try makeRequest(settings: settings, path: "/api/search/metadata", method: "POST", jsonBody: [
                    "trashedAfter": "1970-01-01T00:00:00.000Z",
                    "withDeleted": true,
                    "page": fetchPage,
                    "size": batch,
                    "order": "desc"
                ])
                let (data, resp) = try await session.data(for: req)
                try validateHTTP(resp, data)
                let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let assetsObj = (root["assets"] as? [String: Any]) ?? [:]
                let next = assetsObj["nextPage"] as? String
                let rawItems = assetsObj["items"] as? [[String: Any]] ?? []
                for dict in rawItems {
                    if let tr = dict["isTrashed"] as? Bool, !tr { continue }
                    guard let id = dict["id"] as? String else { continue }
                    let name = (dict["originalFileName"] as? String) ?? (dict["originalPath"] as? String) ?? id
                    let delAt = (dict["deletedAt"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (dict["updatedAt"] as? String)
                    allItems.append(AssetItem(id: id, name: name, type: dict["type"] as? String, trashedAt: delAt, createdAt: dict["fileCreatedAt"] as? String))
                }
                if next == nil || (next ?? "").isEmpty || rawItems.count < batch {
                    break
                }
            }
            // Sort by deletion timestamp descending (most recently deleted first)
            allItems.sort { ($0.trashedAt ?? "") > ($1.trashedAt ?? "") }
            let total = allItems.count
            let start = max(0, (page - 1) * size)
            guard start < total else {
                return TrashResponse(items: [], total: total, count: 0, page: page, nextPage: nil)
            }
            let end = min(total, start + size)
            let slice = Array(allItems[start..<end])
            let nextPage = end < total ? "\(page + 1)" : nil
            return TrashResponse(items: slice, total: total, count: slice.count, page: page, nextPage: nextPage)
        }
    }

    func restoreTrash(settings: HubSettings, ids: [String]) async throws -> Int {
        let path = settings.mode == .hubServer ? "/api/trash/restore" : "/api/trash/restore/assets"
        let req = try makeRequest(settings: settings, path: path, method: "POST", jsonBody: ["ids": ids])
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        let parsed = try? JSONDecoder().decode(TrashActionResponse.self, from: data)
        return parsed?.count ?? ids.count
    }

    func permanentlyDelete(settings: HubSettings, ids: [String]) async throws {
        if settings.mode == .hubServer {
            let req = try makeRequest(settings: settings, path: "/api/trash/delete", method: "POST", jsonBody: ["ids": ids])
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
        } else {
            let req = try makeRequest(settings: settings, path: "/api/assets", method: "DELETE", jsonBody: ["ids": ids, "force": true])
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
        }
    }

    func emptyTrash(settings: HubSettings) async throws -> Int {
        let req = try makeRequest(settings: settings, path: "/api/trash/empty", method: "POST")
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        let parsed = try? JSONDecoder().decode(TrashActionResponse.self, from: data)
        return parsed?.count ?? 0
    }

    // MARK: - Smart GPU Matting (BiRefNet + SAM 2.1 on Desktop Hub)
    func mattingInit(settings: HubSettings, assetId: String) async throws -> MattingInitResponse {
        var req = try makeRequest(settings: settings, path: "/api/matting/init/\(assetId)", method: "POST")
        req.timeoutInterval = 120
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(MattingInitResponse.self, from: data)
    }

    func mattingRefine(
        settings: HubSettings,
        sessionId: String,
        mode: String,
        points: [CGPoint],
        radius: Double
    ) async throws -> MattingStepResponse {
        let ptsPayload: [[String: Double]] = points.map { ["x": Double($0.x), "y": Double($0.y)] }
        var req = try makeRequest(settings: settings, path: "/api/matting/refine", method: "POST", jsonBody: [
            "session_id": sessionId,
            "mode": mode,
            "points": ptsPayload,
            "radius": radius
        ])
        req.timeoutInterval = 60
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(MattingStepResponse.self, from: data)
    }

    func mattingStep(settings: HubSettings, action: String, sessionId: String) async throws -> MattingStepResponse {
        var req = try makeRequest(settings: settings, path: "/api/matting/\(action)", method: "POST", jsonBody: [
            "session_id": sessionId
        ])
        req.timeoutInterval = 30
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        return try JSONDecoder().decode(MattingStepResponse.self, from: data)
    }

    func mattingClose(settings: HubSettings, sessionId: String) async {
        guard let req = try? makeRequest(settings: settings, path: "/api/matting/close", method: "POST", jsonBody: [
            "session_id": sessionId
        ]) else { return }
        _ = try? await session.data(for: req)
    }

    func mattingExportPNG(settings: HubSettings, sessionId: String, assetId: String, name: String, bgColor: String = "") async throws -> Data {
        var req = try makeRequest(settings: settings, path: "/api/matting/export", method: "POST", jsonBody: [
            "session_id": sessionId,
            "asset_id": assetId,
            "action": "download",
            "name": name,
            "bg_color": bgColor
        ])
        req.timeoutInterval = 90
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        return data
    }

    func mattingSaveToImmich(settings: HubSettings, sessionId: String, assetId: String, name: String, replaceOriginal: Bool = false, bgColor: String = "") async throws -> MattingSaveResponse {
        var req = try makeRequest(settings: settings, path: "/api/matting/export", method: "POST", jsonBody: [
            "session_id": sessionId,
            "asset_id": assetId,
            "action": replaceOriginal ? "replace_immich" : "save_immich",
            "name": name,
            "bg_color": bgColor
        ])
        req.timeoutInterval = 90
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data)
        let parsed = try JSONDecoder().decode(MattingSaveResponse.self, from: data)
        if let nid = parsed.new_id {
            bumpCacheBuster(for: nid)
        }
        return parsed
    }

    // MARK: - Upload Local Downloaded Photo to Immich (HubServer LAN/External + Direct Immich)

    func fetchImmichAlbums(settings: HubSettings) async throws -> [HubAlbumSummary] {
        let path = (settings.mode == .hubServer) ? "/api/hub/immich-albums" : "/api/albums"
        var req = try makeRequest(settings: settings, path: path, method: "GET")
        req.timeoutInterval = 15
        let (data, resp) = try await activeSession(for: settings).data(for: req)
        try validateHTTP(resp, data)
        let decoded = try JSONDecoder().decode([HubAlbumSummary].self, from: data)
        return decoded.sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
    }

    func uploadLocalPhotoToImmich(
        settings: HubSettings,
        data: Data,
        filename: String,
        mime: String,
        albumName: String = "",
        favorite: Bool = false
    ) async throws -> (assetId: String, duplicate: Bool) {
        let safeMime = mime.isEmpty ? "image/jpeg" : mime
        let safeName = filename.replacingOccurrences(of: "\"", with: "_")

        if settings.mode == .hubServer {
            let boundary = "Boundary-\(UUID().uuidString)"
            var body = Data()
            func addField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }
            addField("album", albumName.trimmingCharacters(in: .whitespacesAndNewlines))
            addField("favorite", favorite ? "true" : "false")

            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"files\"; filename=\"\(safeName)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(safeMime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

            var req = try makeRequest(settings: settings, path: "/api/hub/upload", method: "POST")
            req.timeoutInterval = 180
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body

            let (respData, resp) = try await activeSession(for: settings).data(for: req)
            try validateHTTP(resp, respData)

            struct UploadItemRes: Codable {
                var status: String?
                var asset_id: String?
                var error: String?
            }
            struct UploadResp: Codable {
                var ok: Bool?
                var results: [UploadItemRes]?
            }
            let parsed = try JSONDecoder().decode(UploadResp.self, from: respData)
            guard let first = parsed.results?.first else {
                throw HubAPIError.httpError(500, "服务端未返回上传结果")
            }
            if first.status == "error" {
                throw HubAPIError.httpError(502, first.error ?? "上传到 Immich 失败")
            }
            return (first.asset_id ?? "", first.status == "duplicate")
        } else {
            let nowISO = ISO8601DateFormatter().string(from: Date())
            let boundary = "Boundary-\(UUID().uuidString)"
            var body = Data()
            func addField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }
            addField("deviceAssetId", "ios-dl-\(UUID().uuidString)")
            addField("deviceId", "immichhub-ios")
            addField("fileCreatedAt", nowISO)
            addField("fileModifiedAt", nowISO)
            addField("isFavorite", favorite ? "true" : "false")

            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(safeName)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(safeMime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

            var upReq = try makeRequest(settings: settings, path: "/api/assets", method: "POST")
            upReq.timeoutInterval = 180
            upReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            upReq.httpBody = body

            let (upData, upResp) = try await activeSession(for: settings).data(for: upReq)
            try validateHTTP(upResp, upData)
            let obj = (try? JSONSerialization.jsonObject(with: upData) as? [String: Any]) ?? [:]
            let assetId = (obj["id"] as? String) ?? ""
            let isDup = (obj["status"] as? String)?.lowercased() == "duplicate"

            let trimmedAlbum = albumName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAlbum.isEmpty && !assetId.isEmpty {
                if let albums = try? await fetchImmichAlbums(settings: settings),
                   let matched = albums.first(where: { $0.albumName == trimmedAlbum }) {
                    let addReq = try makeRequest(settings: settings, path: "/api/albums/\(matched.id)/assets", method: "PUT", jsonBody: ["ids": [assetId]])
                    _ = try? await activeSession(for: settings).data(for: addReq)
                }
            }
            return (assetId, isDup)
        }
    }

    // MARK: - Helpers
    private func validateHTTP(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 422 || http.value(forHTTPHeaderField: "X-Image-Corrupt") == "1" {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = obj["detail"] as? String, !detail.isEmpty {
                throw HubAPIError.corruptImage(detail)
            }
            throw HubAPIError.corruptImage("该文件不是有效图片（可能已损坏或内容为非图片）")
        }
        if http.statusCode < 200 || http.statusCode >= 300 {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = (obj["detail"] as? String) ?? (obj["error"] as? String),
               !detail.isEmpty {
                throw HubAPIError.httpError(http.statusCode, detail)
            }
            let msg = String(data: data.prefix(300), encoding: .utf8) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw HubAPIError.httpError(http.statusCode, msg)
        }
    }

    private func parseImmichAssetArray(_ data: Data) -> [AssetItem] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let rawList: [[String: Any]]
        if let arr = json as? [[String: Any]] {
            rawList = arr
        } else if let dict = json as? [String: Any], let a = dict["assets"] as? [String: Any], let items = a["items"] as? [[String: Any]] {
            rawList = items
        } else {
            return []
        }
        return rawList.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            let name = (d["originalFileName"] as? String) ?? (d["originalPath"] as? String) ?? id
            return AssetItem(id: id, name: name, type: d["type"] as? String, trashedAt: nil, createdAt: d["fileCreatedAt"] as? String)
        }
    }
}

extension UIImage {
    func rotatedByDegrees(_ degrees: CGFloat) -> UIImage {
        let normalized = normalizedOrientation()
        let radians = degrees * .pi / 180
        var newSize = CGRect(origin: .zero, size: normalized.size)
            .applying(CGAffineTransform(rotationAngle: radians)).integral.size
        newSize.width = max(1, floor(newSize.width))
        newSize.height = max(1, floor(newSize.height))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            cg.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            cg.rotate(by: radians)
            normalized.draw(in: CGRect(x: -normalized.size.width / 2, y: -normalized.size.height / 2, width: normalized.size.width, height: normalized.size.height))
        }
    }

    func normalizedOrientation() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Accurately detects whether the image contains any transparent or semi-transparent pixels (< 255 alpha).
    func hasAlphaTransparency() -> Bool {
        guard let cg = cgImage else { return false }
        let info = cg.alphaInfo
        if info == .none || info == .noneSkipFirst || info == .noneSkipLast {
            return false
        }
        let maxSide = 256
        let w = min(maxSide, max(1, cg.width))
        let h = min(maxSide, max(1, cg.height))
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return true
        }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var idx = 3
        let count = pixels.count
        while idx < count {
            if pixels[idx] < 255 {
                return true
            }
            idx += 4
        }
        return false
    }
}
