import Foundation
import UIKit
import ImageIO

enum HubAPIError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case invalidImage
    case missingAPIKey

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "服务器地址无效，请在设置中检查"
        case .httpError(let code, let msg): return "HTTP \(code): \(msg)"
        case .invalidImage: return "无法解析图片数据"
        case .missingAPIKey: return "直连模式需要填写 Immich API Key"
        }
    }
}

final class HubAPI {
    static let shared = HubAPI()

    private let session: URLSession
    private let imageCache = NSCache<NSString, UIImage>()
    private let originalCache = NSCache<NSString, UIImage>()
    private var cacheBusters: [String: String] = [:]
    private let busterLock = NSLock()
    private var inFlight: [String: Task<UIImage, Error>] = [:]
    private let inFlightLock = NSLock()

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 120
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.waitsForConnectivity = true
        cfg.urlCache = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024)
        self.session = URLSession(configuration: cfg)
        imageCache.countLimit = 240
        imageCache.totalCostLimit = 48 * 1024 * 1024
        originalCache.countLimit = 10
        originalCache.totalCostLimit = 96 * 1024 * 1024
    }

    func bumpCacheBuster(for id: String) {
        busterLock.lock()
        cacheBusters[id] = String(Int(Date().timeIntervalSince1970 * 1000))
        busterLock.unlock()
        imageCache.removeAllObjects()
        originalCache.removeAllObjects()
    }

    func cacheBuster(for id: String) -> String {
        busterLock.lock()
        defer { busterLock.unlock() }
        return cacheBusters[id] ?? ""
    }

    func clearImageCache() {
        imageCache.removeAllObjects()
        originalCache.removeAllObjects()
    }

    func cachedImage(settings: HubSettings, assetId: String, kind: String) -> UIImage? {
        let buster = cacheBuster(for: assetId)
        let cacheKey = "\(settings.normalizedBaseURL)|\(kind)|\(assetId)|\(buster)" as NSString
        if kind == "original" {
            return originalCache.object(forKey: cacheKey)
        }
        return imageCache.object(forKey: cacheKey)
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

    // MARK: - Random Assets
    func fetchRandom(settings: HubSettings) async throws -> [AssetItem] {
        if settings.mode == .hubServer {
            let req = try makeRequest(settings: settings, path: "/api/random?count=\(settings.randomCount)")
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
            return try JSONDecoder().decode([AssetItem].self, from: data)
        } else {
            let req = try makeRequest(
                settings: settings,
                path: "/api/search/random",
                method: "POST",
                jsonBody: ["size": settings.randomCount, "type": "IMAGE", "withExif": false]
            )
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, data)
            return parseImmichAssetArray(data)
        }
    }

    // MARK: - Image Fetching (Off-Main-Thread ImageIO Hardware Decode + Retry + Coalescing)
    func fetchImage(settings: HubSettings, assetId: String, kind: String) async throws -> UIImage {
        let buster = cacheBuster(for: assetId)
        let keyStr = "\(settings.normalizedBaseURL)|\(kind)|\(assetId)|\(buster)"
        let cacheKey = keyStr as NSString
        if kind == "original" {
            if let cached = originalCache.object(forKey: cacheKey) { return cached }
        } else if let cached = imageCache.object(forKey: cacheKey) {
            return cached
        }

        // Coalesce identical concurrent requests (e.g. grid + viewer + prefetcher)
        inFlightLock.lock()
        if let existing = inFlight[keyStr] {
            inFlightLock.unlock()
            return try await existing.value
        }

        let maxPixelSize: Int
        switch kind {
        case "thumb": maxPixelSize = 600
        case "preview": maxPixelSize = 2048
        default: maxPixelSize = 3840 // 4K Ultra-HD viewing cap: 3x Retina sharp on iPhone 14 Plus without 200MB RAM spikes!
        }

        let task = Task<UIImage, Error> {
            defer {
                self.inFlightLock.lock()
                self.inFlight.removeValue(forKey: keyStr)
                self.inFlightLock.unlock()
            }
            var lastErr: Error = HubAPIError.invalidImage
            for attempt in 0..<2 {
                let (data, _) = try await self.fetchImageData(settings: settings, assetId: assetId, kind: kind)
                if let img = await Self.decodeImageOffThread(data: data, maxPixelSize: maxPixelSize) {
                    let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
                    if kind == "original" {
                        self.originalCache.setObject(img, forKey: cacheKey, cost: cost)
                    } else {
                        self.imageCache.setObject(img, forKey: cacheKey, cost: cost)
                    }
                    return img
                }
                lastErr = HubAPIError.invalidImage
                if attempt == 0 && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            throw lastErr
        }

        inFlight[keyStr] = task
        inFlightLock.unlock()
        return try await task.value
    }

    /// Fetches full unscaled original image (for lossless Crop/Edit) decoded off the main thread.
    func fetchRawOriginalImage(settings: HubSettings, assetId: String) async throws -> UIImage {
        let (data, _) = try await fetchImageData(settings: settings, assetId: assetId, kind: "original")
        guard let img = await Self.decodeImageOffThread(data: data, maxPixelSize: 0) else {
            throw HubAPIError.invalidImage
        }
        return img
    }

    /// Silently warms cache for adjacent slides in the background.
    func prefetchImage(settings: HubSettings, assetId: String, kind: String) {
        if cachedImage(settings: settings, assetId: assetId, kind: kind) != nil { return }
        Task.detached(priority: .utility) {
            _ = try? await HubAPI.shared.fetchImage(settings: settings, assetId: assetId, kind: kind)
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

    func fetchImageData(settings: HubSettings, assetId: String, kind: String) async throws -> (Data, String) {
        let buster = cacheBuster(for: assetId)
        let q = buster.isEmpty ? "" : (kind == "thumb" || kind == "preview" ? "&t=\(buster)" : "?t=\(buster)")

        let path: String
        if settings.mode == .hubServer {
            let bq = buster.isEmpty ? "" : "?t=\(buster)"
            switch kind {
            case "thumb": path = "/api/thumb/\(assetId)\(bq)"
            case "preview": path = "/api/preview/\(assetId)\(bq)"
            default: path = "/api/original/\(assetId)\(bq)"
            }
        } else {
            switch kind {
            case "thumb": path = "/api/assets/\(assetId)/thumbnail?size=thumbnail\(q)"
            case "preview": path = "/api/assets/\(assetId)/thumbnail?size=preview\(q)"
            default: path = "/api/assets/\(assetId)/original\(q)"
            }
        }

        let maxAttempts = 3
        var lastError: Error = HubAPIError.invalidImage
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { throw CancellationError() }
            do {
                let req = try makeRequest(settings: settings, path: path, accept: "image/*,*/*")
                let (data, resp) = try await session.data(for: req)
                try validateHTTP(resp, data)
                if data.isEmpty {
                    throw HubAPIError.invalidImage
                }
                let mime = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
                return (data, mime)
            } catch {
                lastError = error
                if Task.isCancelled { throw error }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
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
            let req = try makeRequest(settings: settings, path: "/api/trash?page=\(page)&size=\(size)")
            let (data, resp) = try await session.data(for: req)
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

    // MARK: - Helpers
    private func validateHTTP(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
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
