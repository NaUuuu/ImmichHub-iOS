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

struct HubHealthResponse: Codable {
    var ok: Bool?
    var app: String?
    var version: String?
    var lan_ip: String?
    var lan_url: String?
    var port: Int?
    var external_url: String?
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

    // Live active resolved endpoint for HubServer mode
    @Published var activeRoute: ActiveRouteKind = .discovering
    @Published var activeResolvedURL: String = ""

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
