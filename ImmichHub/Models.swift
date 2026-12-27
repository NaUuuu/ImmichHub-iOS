import Foundation
import SwiftUI

enum ConnectionMode: String, CaseIterable, Identifiable {
    case hubServer = "hub"
    case directImmich = "direct"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .hubServer: return "ImmichHub 服务端"
        case .directImmich: return "直连 Immich"
        }
    }
}

enum RoutePreference: String, CaseIterable, Identifiable {
    case auto = "auto"
    case lanOnly = "lan"
    case externalOnly = "external"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动识别切换"
        case .lanOnly: return "仅局域网"
        case .externalOnly: return "仅外网"
        }
    }
}

enum ActiveRouteKind: Equatable {
    case discovering
    case lan
    case external
    case offline

    var label: String {
        switch self {
        case .discovering: return "发现中"
        case .lan: return "局域网"
        case .external: return "外网"
        case .offline: return "未连接"
        }
    }
}

enum WANImageQuality: String, CaseIterable, Identifiable {
    case eco = "eco"
    case fast = "fast"
    case balanced = "balanced"
    case raw = "raw"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .eco: return "超省极速 (约 50KB)"
        case .fast: return "省流极速 (约 75KB · 推荐)"
        case .balanced: return "高清均衡 (约 110KB)"
        case .raw: return "1440p 原预览 (约 280KB)"
        }
    }

    var shortBadge: String {
        switch self {
        case .eco: return "超省流"
        case .fast: return "省流"
        case .balanced: return "均衡省流"
        case .raw: return "1440p"
        }
    }

    var queryValue: String { rawValue }
}

struct AssetItem: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var type: String?
    var trashedAt: String?
    var createdAt: String?

    var displayName: String {
        name.isEmpty ? id : name
    }
}

struct TrashResponse: Codable {
    var items: [AssetItem]
    var total: Int
    var count: Int
    var page: Int
    var nextPage: String?
}

struct RotateResponse: Codable {
    var ok: Bool
    var old_id: String?
    var new_id: String?
    var detail: String?
}

struct TrashActionResponse: Codable {
    var ok: Bool?
    var count: Int?
    var detail: String?
}

enum AppSpace: String, CaseIterable, Identifiable {
    case immich = "immich"
    case openlist = "openlist"
    case downloads = "downloads"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .immich: return "Immich"
        case .openlist: return "网盘"
        case .downloads: return "下载"
        }
    }
}

enum OpenListRoutePreference: String, CaseIterable, Identifiable {
    case auto = "auto"
    case lanOnly = "lan"
    case vpsOnly = "vps"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动切换 (局域网优先)"
        case .lanOnly: return "仅局域网 OpenList"
        case .vpsOnly: return "仅 VPS OpenList"
        }
    }
}

enum OpenListActiveRoute: Equatable {
    case discovering
    case lan
    case vps
    case offline

    var label: String {
        switch self {
        case .discovering: return "检测中"
        case .lan: return "局域网·原图"
        case .vps: return "VPS·缩略图"
        case .offline: return "未连接"
        }
    }
}

struct OpenListItem: Identifiable, Hashable, Codable {
    var id: String
    var path: String
    var folder: String?
    var name: String
    var size: Int64?
    var modified: String?
    var cached: Bool? = nil

    var displayName: String {
        name.isEmpty ? id : name
    }
}

struct OpenListTrashItem: Identifiable, Hashable, Codable {
    var id: String
    var path: String
    var folder: String?
    var name: String
    var size: Int64?
    var deleted_at: Int64?
    var expire_at: Int64?
    var remaining_sec: Int64?
    var status: String?
    var last_err: String?

    var displayName: String { name.isEmpty ? id : name }

    var remainingBadge: String {
        let sec = remaining_sec ?? 0
        if sec <= 0 { return "即将删除" }
        if sec < 60 { return "\(sec)秒后删" }
        return "\((sec + 59) / 60)分后删"
    }

    func toFileItem() -> OpenListItem {
        OpenListItem(id: id, path: path, folder: folder, name: name, size: size, modified: nil)
    }
}

struct OpenListTrashResponse: Codable {
    var items: [OpenListTrashItem]?
    var total: Int?
    var trash_ttl_minutes: Int?
}

struct OpenListBrowseEntry: Identifiable, Hashable, Codable {
    var name: String
    var path: String
    var is_dir: Bool
    var size: Int64?

    var id: String { path }
}

struct OpenListBrowseResponse: Codable {
    var path: String
    var total: Int?
    var entries: [OpenListBrowseEntry]?
}

struct OpenListScanProgress: Codable, Equatable {
    var scanning: Bool?
    var current_folder: String?
    var scanned_dirs: Int?
    var found_images: Int?
    var last_error: String?
    var last_done_at: Int64?
}

struct OpenListHealthResponse: Codable {
    var ok: Bool?
    var mode: String?
    var configured: Bool?
    var openlist_ok: Bool?
    var openlist_version: String?
    var indexed_count: Int?
    var trash_count: Int?
    var trash_ttl_minutes: Int?
    var pending_favorites: Int?
    var folders: [String]?
    var scan: OpenListScanProgress?
    var matting_available: Bool?
    var hot_pool: Int? = nil
    var hot_pool_target: Int? = nil
    var cursor_id: String? = nil
}

struct OpenListFavoriteTask: Identifiable, Hashable, Codable {
    var id: String
    var path: String
    var name: String
    var size: Int64?
    var created_at: Int64?
    var updated_at: Int64?
    var status: String
    var attempts: Int?
    var immich_asset_id: String?
    var last_err: String?

    var statusLabel: String {
        switch status {
        case "pending": return "排队中"
        case "pending_download": return "待局域网下载"
        case "waiting_pc": return "等待电脑上线"
        case "retry_wait": return "网盘重试中"
        case "uploading": return "上传中"
        case "done": return "已入库并删原图"
        case "done_downloaded": return "已下载并删原图"
        case "done_readonly": return "已入库(只读盘)"
        case "failed": return "失败"
        default: return status
        }
    }
}

struct OpenListFavoritesResponse: Codable {
    var items: [OpenListFavoriteTask]?
    var pending: Int?
}

struct OpenListDeleteResponse: Codable {
    var ok: Bool?
    var count: Int?
    var trash_ttl_minutes: Int?
    var trash_count: Int?
}

struct OpenListRestoreResponse: Codable {
    var ok: Bool?
    var count: Int?
    var items: [OpenListItem]?
    var trash_count: Int?
}

struct OpenListTokenSyncStatus: Codable {
    var enabled: Bool?
    var mount_path: String?
    var syncing: Bool?
    var last_sync_at: Int64?
    var last_status: String?
    var last_error: String?
    var exp_unix: Int64?
    var exp_date: String?
}

struct OpenListTokenSyncResult: Codable {
    var ok: Bool?
    var changed: Bool?
    var message: String?
    var detail: String?
    var status: OpenListTokenSyncStatus?
}

struct OpenListEditResponse: Codable {
    var ok: Bool?
    var old_id: String?
    var new_id: String?
    var filename: String?
    var item: OpenListItem?
}

struct HubAlbumSummary: Identifiable, Hashable, Codable {
    var id: String
    var albumName: String
    var assetCount: Int?
}

struct HubHealthResponse: Codable {
    var ok: Bool?
    var app: String?
    var version: String?
    var lan_ip: String?
    var lan_url: String?
    var port: Int?
    var external_url: String?
    var openlist_vps_url: String?
    var openlist_vps_token: String?
}

final class HubSettings: ObservableObject {
    @AppStorage("connectionMode") var modeRaw: String = ConnectionMode.hubServer.rawValue
    @AppStorage("routePreference") var routePrefRaw: String = RoutePreference.auto.rawValue

    // Discovered or user-provided LAN URL (auto-populated via Bonjour/UDP discovery; empty by default)
    @AppStorage("hubLANURL") var hubLANURL: String = ""
    // External URL (auto-synced from server /healthz when connected on LAN, or editable manually)
    @AppStorage("hubExternalURL") var hubExternalURL: String = ""

    // Direct Immich fallback settings
    @AppStorage("directImmichURL") var directImmichURL: String = ""
    @AppStorage("directAPIKey") var directAPIKey: String = ""

    @AppStorage("randomCount") var randomCount: Int = 50
    @AppStorage("gridColumns") var gridColumns: Int = 2
    @AppStorage("wanImageQuality") var wanQualityRaw: String = WANImageQuality.fast.rawValue

    // OpenList Cloud Screening settings (persisted independently so VPS works even when PC is powered off!)
    @AppStorage("olRoutePreference") var olRoutePrefRaw: String = OpenListRoutePreference.auto.rawValue
    @AppStorage("olVPSURL") var olVPSURL: String = ""
    @AppStorage("olVPSToken") var olVPSToken: String = ""
    @AppStorage("olTrashTTLMinutes") var olTrashTTLMinutes: Int = 15
    @AppStorage("olRollingRefill") var olRollingRefill: Bool = true

    // Downloads page 1-tap Immich upload preferences (configured in settings / top-bar sheet, never blocking upload!)
    @AppStorage("dlUploadAlbumName") var dlUploadAlbumName: String = ""
    @AppStorage("dlUploadFavorite") var dlUploadFavorite: Bool = false
    @AppStorage("dlDeleteAfterImmichUpload") var dlDeleteAfterImmichUpload: Bool = false

    // Live active resolved endpoint for HubServer mode
    @Published var activeRoute: ActiveRouteKind = .discovering
    @Published var activeResolvedURL: String = ""

    // Live active resolved endpoint for OpenList screening mode
    @Published var olActiveRoute: OpenListActiveRoute = .discovering
    @Published var olActiveURL: String = ""
    @Published var olMattingAvailable: Bool = false

    var olRoutePreference: OpenListRoutePreference {
        get { OpenListRoutePreference(rawValue: olRoutePrefRaw) ?? .auto }
        set { olRoutePrefRaw = newValue.rawValue; objectWillChange.send() }
    }

    /// True when OpenList screening is currently routed via VPS (thumbnail/preview mode).
    var isOpenListVPS: Bool {
        olActiveRoute == .vps
    }

    /// True when OpenList screening is on LAN Windows ImmichHub (original + GPU matting available).
    var isOpenListLAN: Bool {
        olActiveRoute == .lan
    }

    /// Base URL for active OpenList service (LAN ImmichHub or remote VPS OpenList server).
    var olNormalizedBaseURL: String {
        if !olActiveURL.isEmpty {
            return Self.normalizeURL(olActiveURL)
        }
        if olRoutePreference == .vpsOnly {
            return Self.normalizeURL(olVPSURL)
        }
        let lan = Self.normalizeURL(hubLANURL)
        if !lan.isEmpty && olRoutePreference != .vpsOnly {
            return lan
        }
        return Self.normalizeURL(olVPSURL)
    }

    /// Auth token sent ONLY to VPS openlist-hub endpoint.
    var olEffectiveToken: String {
        if olActiveRoute == .vps {
            return olVPSToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let active = Self.normalizeURL(olActiveURL)
        let vps = Self.normalizeURL(olVPSURL)
        if !vps.isEmpty && active == vps {
            return olVPSToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    var mode: ConnectionMode {
        get { ConnectionMode(rawValue: modeRaw) ?? .hubServer }
        set { modeRaw = newValue.rawValue; objectWillChange.send() }
    }

    var routePreference: RoutePreference {
        get { RoutePreference(rawValue: routePrefRaw) ?? .auto }
        set { routePrefRaw = newValue.rawValue; objectWillChange.send() }
    }

    var wanQuality: WANImageQuality {
        get { WANImageQuality(rawValue: wanQualityRaw) ?? .fast }
        set { wanQualityRaw = newValue.rawValue; objectWillChange.send() }
    }

    /// True when connected to our ImmichHub server via the external (WAN/frp) route.
    var isHubExternalWAN: Bool {
        mode == .hubServer && activeRoute == .external
    }

    /// True whenever the active route is over WAN (Hub external or Direct Immich non-LAN host).
    var isExternalDataSaver: Bool {
        if mode == .hubServer {
            return activeRoute == .external
        }
        return !Self.isLocalLANURL(directImmichURL)
    }

    static func isLocalLANURL(_ raw: String) -> Bool {
        let norm = normalizeURL(raw)
        guard let host = URL(string: norm)?.host?.lowercased(), !host.isEmpty else { return true }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        if host.hasPrefix("192.168.") || host.hasPrefix("10.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    static var appVersionString: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(ver) (\(build))"
    }

    static func normalizeURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    var normalizedBaseURL: String {
        if mode == .directImmich {
            return Self.normalizeURL(directImmichURL)
        }
        if !activeResolvedURL.isEmpty {
            return Self.normalizeURL(activeResolvedURL)
        }
        let lan = Self.normalizeURL(hubLANURL)
        if !lan.isEmpty { return lan }
        return Self.normalizeURL(hubExternalURL)
    }
}

// MARK: - Smart Classification Models (Synced with Desktop Server)

struct ClassifyCategoryItem: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var group: String
    var immich_tag: String?
    var enabled: Bool
    var is_builtin: Bool?
    var count: Int
}

struct ClassifyFilterState: Codable, Equatable {
    var include: [String]
    var exclude: [String]
    var match_mode: String
    var updated_at: Int64

    static let empty = ClassifyFilterState(include: [], exclude: [], match_mode: "smart", updated_at: 0)
    var isActive: Bool { !include.isEmpty || !exclude.isEmpty }
}

struct ClassifySettingsState: Codable {
    var sync_immich_tags: Bool
    var enable_dynamic: Bool
    var auto_classify_new: Bool
    var filter: ClassifyFilterState?
}

struct ClassifyScanStatus: Codable {
    var available: Bool
    var avail_msg: String?
    var running: Bool
    var paused: Bool
    var mode: String?
    var provider: String?
    var total_assets: Int
    var classified: Int
    var pending: Int
    var manual_locked: Int
    var unsynced_tags: Int
    var session_done: Int
    var session_total: Int
    var speed_ips: Double
    var eta_sec: Int
    var last_error: String?
    var tag_syncing: Bool?
}

struct ClassifyStatusResponse: Codable {
    var status: ClassifyScanStatus
    var settings: ClassifySettingsState
    var filter: ClassifyFilterState
    var match_count: Int
    var categories: [ClassifyCategoryItem]
}

struct ClassifyFilterUpdateResponse: Codable {
    var ok: Bool?
    var filter: ClassifyFilterState
    var match_count: Int
}

struct AssetCatScore: Identifiable, Hashable, Codable {
    var id: String
    var name: String?
    var group: String?
    var score: Double?
    var source: String?

    var displayName: String {
        (name?.isEmpty == false) ? name! : id
    }
}

struct AssetClassifyInfo: Codable {
    var asset_id: String
    var classified: Bool
    var manual_lock: Bool
    var immich_synced: Bool?
    var classified_at: Int64?
    var categories: [AssetCatScore]
}

struct AssetClassifyUpdateResponse: Codable {
    var ok: Bool?
    var info: AssetClassifyInfo
}
