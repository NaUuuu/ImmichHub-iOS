import Foundation
import UIKit

final class OpenListAPI: @unchecked Sendable {
    static let shared = OpenListAPI()

    private final class InFlightEntry: @unchecked Sendable {
        let task: Task<UIImage, Error>
        var waiters: Int = 0
        init(task: Task<UIImage, Error>) { self.task = task }
    }

    private let lanSession: URLSession
    private let vpsSession: URLSession
    private let imageCache = NSCache<NSString, UIImage>()
    private let originalCache = NSCache<NSString, UIImage>()
    private var cacheBusters: [String: String] = [:]
    private let busterLock = NSLock()
    private var inFlight: [String: InFlightEntry] = [:]
    private let inFlightLock = NSLock()

    private let diskCacheDir: URL
    private let diskQueue = DispatchQueue(label: "com.immichhub.ol.diskcache", qos: .utility)
    private var diskWriteCounter = 0
    private let diskCacheMaxBytes: Int64 = 200 * 1024 * 1024
    private let diskCacheTargetBytes: Int64 = 140 * 1024 * 1024

    private init() {
        let lanCfg = URLSessionConfiguration.default
        lanCfg.timeoutIntervalForRequest = 60
        lanCfg.timeoutIntervalForResource = 180
        lanCfg.httpMaximumConnectionsPerHost = 12
        lanCfg.waitsForConnectivity = true
        self.lanSession = URLSession(configuration: lanCfg)

        let vpsCfg = URLSessionConfiguration.default
        vpsCfg.timeoutIntervalForRequest = 60
        vpsCfg.timeoutIntervalForResource = 150
        vpsCfg.httpMaximumConnectionsPerHost = 8
        vpsCfg.waitsForConnectivity = true
        self.vpsSession = URLSession(configuration: vpsCfg)

        imageCache.countLimit = 260
        imageCache.totalCostLimit = 56 * 1024 * 1024
        originalCache.countLimit = 8
        originalCache.totalCostLimit = 96 * 1024 * 1024

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("OpenListImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDir = dir
    }

    private func session(for settings: HubSettings) -> URLSession {
        settings.isOpenListVPS ? vpsSession : lanSession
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
        cacheBusters[id] = String(Int(Date().timeIntervalSince1970 * 1000))
        busterLock.unlock()
        for mode in ["thumb", "preview", "original"] {
            let key = "\(mode)|\(id)"
            imageCache.removeObject(forKey: key as NSString)
            originalCache.removeObject(forKey: key as NSString)
            diskQueue.async { [diskCacheDir] in
                try? FileManager.default.removeItem(at: diskCacheDir.appendingPathComponent(Self.safeFileName(key)))
            }
        }
    }

    /// Immediately seeds memory cache with a locally edited UIImage so switching back to the viewer/grid
    /// shows the cropped/rotated result in 0ms without flashing or re-downloading!
    func seedImageCache(for id: String, image: UIImage) {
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
    }

    func clearCache() {
        imageCache.removeAllObjects()
        originalCache.removeAllObjects()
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
        guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { return }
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

    private func cachedUIImage(for fileId: String, mode: String, buster: String) -> UIImage? {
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
        for c in candidates {
            let key = buster.isEmpty ? "\(c)|\(fileId)" : "\(c)|\(fileId)|\(buster)"
            if let raw = diskRead(key: key), let img = UIImage(data: raw) {
                let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                let cache = (c == "original") ? originalCache : imageCache
                cache.setObject(img, forKey: key as NSString, cost: max(1, cost))
                return img
            }
        }
        return nil
    }

    // MARK: - Media Fetch (Coalesced, Cancellable, Priority-Aware)

    func fetchImage(settings: HubSettings, fileId: String, mode: String, highPriority: Bool = false) async throws -> UIImage {
        let buster = cacheBuster(for: fileId)
        if let hit = cachedUIImage(for: fileId, mode: mode, buster: buster) {
            return hit
        }

        let key = buster.isEmpty ? "\(mode)|\(fileId)" : "\(mode)|\(fileId)|\(buster)"
        let priority = highPriority ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
        let sess = session(for: settings)

        let entry: InFlightEntry = inFlightLock.withLock {
            if let existing = inFlight[key] {
                existing.waiters += 1
                return existing
            }
            let t = Task<UIImage, Error> {
                var path = "/api/openlist/media/\(fileId)?mode=\(mode)"
                if !buster.isEmpty { path += "&t=\(buster)" }
                let req = try self.makeRequest(settings: settings, path: path, method: "GET", timeout: mode == "original" ? 120 : 65)
                let (data, resp) = try await self.performDataRequest(req, using: sess, priority: priority)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    throw HubAPIError.httpError(code, Self.extractDetail(from: data) ?? "图片加载失败")
                }
                guard let img = UIImage(data: data) else {
                    throw HubAPIError.invalidImage
                }
                let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                let cache = (mode == "original") ? self.originalCache : self.imageCache
                cache.setObject(img, forKey: key as NSString, cost: max(1, cost))
                if mode != "original" || data.count <= 16 * 1024 * 1024 {
                    self.diskWrite(key: key, data: data)
                }
                return img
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
                if self.inFlight[key] === entry {
                    self.inFlight.removeValue(forKey: key)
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

    func fetchOriginalData(settings: HubSettings, fileId: String) async throws -> (Data, String) {
        let req = try makeRequest(settings: settings, path: "/api/openlist/media/\(fileId)?mode=original", method: "GET", timeout: 150)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings), priority: URLSessionTask.highPriority)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw HubAPIError.httpError(code, Self.extractDetail(from: data) ?? "下载原图失败")
        }
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
        return (data, mime)
    }

    // MARK: - API Calls

    func health(settings: HubSettings) async throws -> OpenListHealthResponse {
        let req = try makeRequest(settings: settings, path: "/api/openlist/health", method: "GET", timeout: 10)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListHealthResponse.self, data: data, response: resp)
    }

    func browse(settings: HubSettings, path: String) async throws -> OpenListBrowseResponse {
        let q = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "%2F"
        let req = try makeRequest(settings: settings, path: "/api/openlist/browse?path=\(q)", method: "GET", timeout: 45)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListBrowseResponse.self, data: data, response: resp)
    }

    func setFolders(settings: HubSettings, folders: [String], scan: Bool = true) async throws -> OpenListHealthResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/folders", method: "POST", timeout: 25)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["folders": folders, "scan": scan])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListHealthResponse.self, data: data, response: resp)
    }

    func triggerScan(settings: HubSettings, refresh: Bool = false) async throws {
        var req = try makeRequest(settings: settings, path: "/api/openlist/scan", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["refresh": refresh])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "启动扫描失败")
        }
    }

    func fetchRandom(settings: HubSettings, count: Int, exclude: [String] = []) async throws -> [OpenListItem] {
        if exclude.isEmpty {
            let req = try makeRequest(settings: settings, path: "/api/openlist/random?count=\(count)", method: "GET", timeout: 20)
            let (data, resp) = try await performDataRequest(req, using: session(for: settings), priority: URLSessionTask.highPriority)
            return try decodeJSON([OpenListItem].self, data: data, response: resp)
        }
        var req = try makeRequest(settings: settings, path: "/api/openlist/random", method: "POST", timeout: 20)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["count": count, "exclude": exclude])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings), priority: URLSessionTask.highPriority)
        return try decodeJSON([OpenListItem].self, data: data, response: resp)
    }

    func softDelete(settings: HubSettings, ids: [String]) async throws -> OpenListDeleteResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/delete", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListDeleteResponse.self, data: data, response: resp)
    }

    func fetchTrash(settings: HubSettings, countOnly: Bool = false) async throws -> OpenListTrashResponse {
        let suffix = countOnly ? "?count_only=1" : ""
        let req = try makeRequest(settings: settings, path: "/api/openlist/trash\(suffix)", method: "GET", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListTrashResponse.self, data: data, response: resp)
    }

    func restoreTrash(settings: HubSettings, ids: [String]) async throws -> OpenListRestoreResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/restore", method: "POST", timeout: 20)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListRestoreResponse.self, data: data, response: resp)
    }

    func purgeTrash(settings: HubSettings, ids: [String], all: Bool = false) async throws -> OpenListDeleteResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/purge", method: "POST", timeout: 60)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": all ? [] : ids, "all": all])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListDeleteResponse.self, data: data, response: resp)
    }

    func setTrashTTL(settings: HubSettings, minutes: Int) async throws {
        var req = try makeRequest(settings: settings, path: "/api/openlist/trash/ttl", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["minutes": minutes])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "保存失败")
        }
    }

    func favorite(settings: HubSettings, id: String) async throws -> Int {
        var req = try makeRequest(settings: settings, path: "/api/openlist/favorite", method: "POST", timeout: 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": id])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        struct FavResp: Codable { var ok: Bool?; var pending_favorites: Int? }
        let out = try decodeJSON(FavResp.self, data: data, response: resp)
        return out.pending_favorites ?? 0
    }

    func fetchFavorites(settings: HubSettings) async throws -> OpenListFavoritesResponse {
        let req = try makeRequest(settings: settings, path: "/api/openlist/favorites", method: "GET", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        return try decodeJSON(OpenListFavoritesResponse.self, data: data, response: resp)
    }

    func retryFavorites(settings: HubSettings) async throws {
        let req = try makeRequest(settings: settings, path: "/api/openlist/favorites/retry", method: "POST", timeout: 15)
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw HubAPIError.httpError(http.statusCode, Self.extractDetail(from: data) ?? "重试失败")
        }
    }

    func rotate(settings: HubSettings, id: String, angle: Int) async throws -> OpenListEditResponse {
        var req = try makeRequest(settings: settings, path: "/api/openlist/rotate", method: "POST", timeout: 120)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": id, "angle": angle])
        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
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

        let (data, resp) = try await performDataRequest(req, using: session(for: settings))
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
