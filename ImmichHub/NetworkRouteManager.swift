import Foundation
import Network
import Darwin

/// Automatically discovers ImmichHub on the local network (Bonjour + UDP broadcast)
/// and seamlessly switches between LAN and External URLs based on reachability and network path.
final class NetworkRouteManager: ObservableObject {
    static let shared = NetworkRouteManager()

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.immichhub.pathmonitor")
    private var lastIsCellular: Bool?
    private var lastIsWiFi: Bool?
    private var lastResolvedAt: Date?
    private var lastResolvedCellular: Bool?
    private var lastResolvedWiFi: Bool?
    private var isResolving = false
    private var isResolvingOL = false
    private var lastOLResolvedAt: Date?
    private var lastOLResolvedCellular: Bool?
    private var lastOLResolvedWiFi: Bool?

    private var onRouteChangedCallback: (() -> Void)?
    private var onOLRouteChangedCallback: (() -> Void)?

    private init() {}

    func startMonitoring(settings: HubSettings, onRouteChanged: @escaping () -> Void, onOLRouteChanged: (() -> Void)? = nil) {
        self.onRouteChangedCallback = onRouteChanged
        if let onOL = onOLRouteChanged {
            self.onOLRouteChangedCallback = onOL
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let isCell = path.usesInterfaceType(.cellular)
            let isWifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            if self.lastIsCellular != isCell || self.lastIsWiFi != isWifi {
                self.lastIsCellular = isCell
                self.lastIsWiFi = isWifi
                Task { @MainActor in
                    let prev = settings.activeResolvedURL
                    let prevOL = settings.olActiveURL
                    async let r1: Void = self.resolveBestRoute(settings: settings, force: true)
                    async let r2: Void = self.resolveOpenListRoute(settings: settings, force: true)
                    _ = await (r1, r2)
                    if settings.activeResolvedURL != prev && !settings.activeResolvedURL.isEmpty {
                        self.onRouteChangedCallback?()
                    }
                    if settings.olActiveURL != prevOL && !settings.olActiveURL.isEmpty {
                        self.onOLRouteChangedCallback?()
                    }
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func setOLRouteChangedCallback(_ cb: @escaping () -> Void) {
        self.onOLRouteChangedCallback = cb
    }

    @MainActor
    func resolveBestRoute(settings: HubSettings, force: Bool = false) async {
        guard settings.mode == .hubServer else {
            settings.activeRoute = settings.normalizedBaseURL.isEmpty ? .offline : .lan
            return
        }
        if isResolving { return }

        // Skip redundant discovery on quick app resumes if route is already healthy on the same network interface
        if !force,
           (settings.activeRoute == .lan || settings.activeRoute == .external),
           !settings.activeResolvedURL.isEmpty,
           lastResolvedCellular == lastIsCellular,
           lastResolvedWiFi == lastIsWiFi,
           let ts = lastResolvedAt,
           Date().timeIntervalSince(ts) < 120 {
            return
        }

        isResolving = true
        defer { isResolving = false }

        if settings.activeResolvedURL.isEmpty || force {
            settings.activeRoute = .discovering
        }
        let pref = settings.routePreference
        // Discard any previously cached IPv6 URL (e.g. link-local fe80::) so we always resolve IPv4 on LAN
        var cachedLAN = HubSettings.normalizeURL(settings.hubLANURL)
        if Self.isIPv6URL(cachedLAN) {
            cachedLAN = ""
            settings.hubLANURL = ""
        }
        let extURL = HubSettings.normalizeURL(settings.hubExternalURL)

        // 1. Explicit External-Only or Cellular network -> go directly to External URL (zero LAN wait)
        let onCellularOnly = (lastIsCellular == true && lastIsWiFi != true)
        if pref == .externalOnly || (pref == .auto && onCellularOnly) {
            if !extURL.isEmpty, let health = await probeHealth(baseURL: extURL, timeout: 4.0) {
                applyHealthResult(settings: settings, baseURL: extURL, health: health, kind: .external)
                return
            }
            if !extURL.isEmpty && (pref == .externalOnly || onCellularOnly) {
                settings.activeResolvedURL = extURL
                settings.activeRoute = .external
                markResolved()
                return
            }
            if pref == .externalOnly {
                settings.activeResolvedURL = ""
                settings.activeRoute = .offline
                return
            }
        }

        // 2. Fast-path: probe cached LAN URL first (0.65s timeout on local Wi-Fi is plenty)
        if !cachedLAN.isEmpty, let health = await probeHealth(baseURL: cachedLAN, timeout: 0.65) {
            applyHealthResult(settings: settings, baseURL: cachedLAN, health: health, kind: .lan)
            return
        }

        // 3. Parallel LAN discovery (1.0s) + External probe so non-home Wi-Fi never stalls 3.4s!
        let canUseExternal = (pref != .lanOnly && !extURL.isEmpty)
        async let lanDiscovered = discoverOnLAN(timeoutSeconds: 1.0)
        async let extProbe: HubHealthResponse? = canUseExternal ? probeHealth(baseURL: extURL, timeout: 3.5) : nil

        if let discovered = await lanDiscovered {
            let discoveredURL = HubSettings.normalizeURL(discovered.url)
            if !discoveredURL.isEmpty, !Self.isIPv6URL(discoveredURL), let health = await probeHealth(baseURL: discoveredURL, timeout: 1.2) {
                applyHealthResult(settings: settings, baseURL: discoveredURL, health: health, kind: .lan)
                return
            } else if !discoveredURL.isEmpty, !Self.isIPv6URL(discoveredURL) {
                settings.hubLANURL = discoveredURL
                if let ext = discovered.externalURL, !ext.isEmpty {
                    settings.hubExternalURL = HubSettings.normalizeURL(ext)
                }
                settings.activeResolvedURL = discoveredURL
                settings.activeRoute = .lan
                markResolved()
                return
            }
        }

        // 4. Fallback to External URL (already probed in parallel above!)
        if pref != .lanOnly {
            let latestExt = HubSettings.normalizeURL(settings.hubExternalURL)
            if !latestExt.isEmpty {
                if latestExt == extURL, let health = await extProbe {
                    applyHealthResult(settings: settings, baseURL: latestExt, health: health, kind: .external)
                    return
                }
                if latestExt != extURL, let health = await probeHealth(baseURL: latestExt, timeout: 3.5) {
                    applyHealthResult(settings: settings, baseURL: latestExt, health: health, kind: .external)
                    return
                }
                settings.activeResolvedURL = latestExt
                settings.activeRoute = .external
                markResolved()
                return
            }
        }

        settings.activeRoute = .offline
    }

    private func markResolved() {
        lastResolvedAt = Date()
        lastResolvedCellular = lastIsCellular
        lastResolvedWiFi = lastIsWiFi
    }

    @MainActor
    private func applyHealthResult(settings: HubSettings, baseURL: String, health: HubHealthResponse, kind: ActiveRouteKind) {
        if kind == .lan {
            settings.hubLANURL = baseURL
            // Automatically learn and keep the external (frp) URL synced from LAN server!
            if let ext = health.external_url, !ext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let normExt = HubSettings.normalizeURL(ext)
                if !normExt.isEmpty {
                    settings.hubExternalURL = normExt
                }
            }
            // Automatically learn VPS OpenList URL & Token from LAN Windows ImmichHub!
            if let olVPS = health.openlist_vps_url, !olVPS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let normVPS = HubSettings.normalizeURL(olVPS)
                if !normVPS.isEmpty {
                    settings.olVPSURL = normVPS
                }
            }
            if let olTok = health.openlist_vps_token, !olTok.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings.olVPSToken = olTok.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        settings.activeResolvedURL = baseURL
        settings.activeRoute = kind
        markResolved()
    }

    /// Independently resolves the best OpenList screening endpoint (LAN Windows ImmichHub vs VPS openlist-hub).
    /// Completely decoupled from ImmichHub PC availability: when PC is powered off, seamlessly connects to VPS!
    @MainActor
    func resolveOpenListRoute(settings: HubSettings, force: Bool = false) async {
        if isResolvingOL { return }
        if !force,
           (settings.olActiveRoute == .lan || settings.olActiveRoute == .vps),
           !settings.olActiveURL.isEmpty,
           lastOLResolvedCellular == lastIsCellular,
           lastOLResolvedWiFi == lastIsWiFi,
           let ts = lastOLResolvedAt,
           Date().timeIntervalSince(ts) < 90 {
            return
        }

        isResolvingOL = true
        defer { isResolvingOL = false }

        if settings.olActiveURL.isEmpty || force {
            settings.olActiveRoute = .discovering
        }

        let pref = settings.olRoutePreference
        var cachedLAN = HubSettings.normalizeURL(settings.hubLANURL)
        if Self.isIPv6URL(cachedLAN) { cachedLAN = "" }
        let vpsURL = HubSettings.normalizeURL(settings.olVPSURL)
        let vpsToken = settings.olVPSToken.trimmingCharacters(in: .whitespacesAndNewlines)

        func applyOL(url: String, kind: OpenListActiveRoute, health: OpenListHealthResponse?) {
            settings.olActiveURL = url
            settings.olActiveRoute = kind
            settings.olMattingAvailable = (kind == .lan) && (health?.matting_available ?? true)
            if let ttl = health?.trash_ttl_minutes, ttl >= 1 {
                settings.olTrashTTLMinutes = ttl
            }
            lastOLResolvedAt = Date()
            lastOLResolvedCellular = lastIsCellular
            lastOLResolvedWiFi = lastIsWiFi
        }

        // 1. Explicit VPS-Only or Cellular-Only -> go straight to VPS with zero LAN wait!
        let onCellularOnly = (lastIsCellular == true && lastIsWiFi != true)
        if pref == .vpsOnly || (pref == .auto && onCellularOnly) {
            if !vpsURL.isEmpty, let h = await probeOpenListHealth(baseURL: vpsURL, token: vpsToken, timeout: 4.5) {
                applyOL(url: vpsURL, kind: .vps, health: h)
                return
            }
            if !vpsURL.isEmpty {
                applyOL(url: vpsURL, kind: .vps, health: nil)
                return
            }
            if pref == .vpsOnly {
                settings.olActiveURL = ""
                settings.olActiveRoute = .offline
                settings.olMattingAvailable = false
                return
            }
        }

        // 2. Fast-path: probe cached LAN Windows OpenList (0.65s) in parallel with VPS probe!
        let canUseVPS = (pref != .lanOnly && !vpsURL.isEmpty)
        async let vpsProbe: OpenListHealthResponse? = canUseVPS ? probeOpenListHealth(baseURL: vpsURL, token: vpsToken, timeout: 4.0) : nil

        if !cachedLAN.isEmpty, let lanH = await probeOpenListHealth(baseURL: cachedLAN, token: "", timeout: 0.70), lanH.openlist_ok == true {
            applyOL(url: cachedLAN, kind: .lan, health: lanH)
            return
        }

        // 3. Try quick LAN Bonjour/UDP discovery (1.0s) if cached LAN missed
        if let hit = await discoverOnLAN(timeoutSeconds: 1.0) {
            let discoveredURL = HubSettings.normalizeURL(hit.url)
            if !discoveredURL.isEmpty, !Self.isIPv6URL(discoveredURL),
               let lanH = await probeOpenListHealth(baseURL: discoveredURL, token: "", timeout: 1.2),
               lanH.openlist_ok == true {
                settings.hubLANURL = discoveredURL
                applyOL(url: discoveredURL, kind: .lan, health: lanH)
                return
            }
        }

        // 4. Fallback seamlessly to VPS OpenList (works 100% even when local PC is powered OFF!)
        if pref != .lanOnly {
            let latestVPS = HubSettings.normalizeURL(settings.olVPSURL)
            let latestTok = settings.olVPSToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !latestVPS.isEmpty {
                if latestVPS == vpsURL, let h = await vpsProbe {
                    applyOL(url: latestVPS, kind: .vps, health: h)
                    return
                }
                if latestVPS != vpsURL, let h = await probeOpenListHealth(baseURL: latestVPS, token: latestTok, timeout: 4.0) {
                    applyOL(url: latestVPS, kind: .vps, health: h)
                    return
                }
                applyOL(url: latestVPS, kind: .vps, health: nil)
                return
            }
        }

        // 5. Last resort if LAN-only and cachedLAN exists
        if pref == .lanOnly && !cachedLAN.isEmpty {
            applyOL(url: cachedLAN, kind: .lan, health: nil)
            return
        }

        settings.olActiveRoute = .offline
        settings.olMattingAvailable = false
    }

    private func probeOpenListHealth(baseURL: String, token: String, timeout: TimeInterval) async -> OpenListHealthResponse? {
        guard let url = URL(string: baseURL + "/api/openlist/health") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-API-Token")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(OpenListHealthResponse.self, from: data)
            if decoded.ok == true {
                return decoded
            }
        } catch {}
        return nil
    }

    private func probeHealth(baseURL: String, timeout: TimeInterval) async -> HubHealthResponse? {
        guard let url = URL(string: baseURL + "/healthz") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(HubHealthResponse.self, from: data)
            if decoded.ok == true && (decoded.app == nil || decoded.app == "ImmichHub") {
                return decoded
            }
        } catch {}
        return nil
    }

    private struct DiscoveryHit {
        let url: String
        let externalURL: String?
    }

    /// Runs UDP broadcast discovery and Bonjour `_immichhub._tcp` browsing in parallel and returns the first valid hit.
    private func discoverOnLAN(timeoutSeconds: Double) async -> DiscoveryHit? {
        await withTaskGroup(of: DiscoveryHit?.self) { group in
            group.addTask {
                await self.discoverViaUDP(timeoutSeconds: timeoutSeconds)
            }
            group.addTask {
                await self.discoverViaBonjour(timeoutSeconds: timeoutSeconds)
            }
            for await result in group {
                if let hit = result {
                    group.cancelAll()
                    return hit
                }
            }
            return nil
        }
    }

    // MARK: - UDP Broadcast Discovery (Port 18898)
    private func discoverViaUDP(timeoutSeconds: Double) async -> DiscoveryHit? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var resumed = false
                func finish(_ hit: DiscoveryHit?) {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: hit)
                }

                let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard fd >= 0 else { finish(nil); return }
                defer { close(fd) }

                var broadcastEnable: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))

                let sec = Int(timeoutSeconds)
                let usec = Int32((timeoutSeconds - Double(sec)) * 1_000_000)
                var tv = timeval(tv_sec: sec, tv_usec: usec)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var dest = sockaddr_in()
                dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dest.sin_family = sa_family_t(AF_INET)
                dest.sin_port = UInt16(18898).bigEndian
                dest.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

                let payload = Array("IMMICH_HUB_DISCOVER".utf8)
                withUnsafePointer(to: &dest) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(fd, payload, payload.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }

                var buf = [UInt8](repeating: 0, count: 1024)
                var fromAddr = sockaddr_in()
                var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &fromAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, &buf, buf.count, 0, sa, &fromLen)
                    }
                }
                guard n > 0 else { finish(nil); return }
                let data = Data(buf.prefix(n))
                if let resp = try? JSONDecoder().decode(HubHealthResponse.self, from: data), resp.ok == true {
                    if let lan = resp.lan_url, !lan.isEmpty {
                        finish(DiscoveryHit(url: lan, externalURL: resp.external_url))
                        return
                    }
                    if let port = resp.port {
                        var ipStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        var addrCopy = fromAddr.sin_addr
                        inet_ntop(AF_INET, &addrCopy, &ipStr, socklen_t(INET_ADDRSTRLEN))
                        let ip = String(cString: ipStr)
                        if !ip.isEmpty {
                            finish(DiscoveryHit(url: "http://\(ip):\(port)", externalURL: resp.external_url))
                            return
                        }
                    }
                }
                finish(nil)
            }
        }
    }

    private static func isIPv6URL(_ urlString: String) -> Bool {
        if urlString.contains("[") || urlString.contains("]") { return true }
        if let host = URL(string: urlString)?.host, host.contains(":") { return true }
        return false
    }

    // MARK: - Bonjour / mDNS Discovery (_immichhub._tcp, IPv4 Only)
    private func discoverViaBonjour(timeoutSeconds: Double) async -> DiscoveryHit? {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.immichhub.bonjour")
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: "_immichhub._tcp", domain: nil), using: params)
            let lock = NSLock()
            var finished = false
            var activeConnections: [NWConnection] = []

            func complete(_ hit: DiscoveryHit?) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                browser.cancel()
                activeConnections.forEach { $0.cancel() }
                activeConnections.removeAll()
                continuation.resume(returning: hit)
            }

            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    if case .bonjour(let txt) = result.metadata {
                        if let ip = txt["ip"], !ip.isEmpty, !ip.contains(":"),
                           let portStr = txt["port"], !portStr.isEmpty {
                            complete(DiscoveryHit(url: "http://\(ip):\(portStr)", externalURL: nil))
                            return
                        }
                    }
                    // Force IPv4-only TCP resolution so link-local IPv6 (fe80::) is never picked
                    let tcpParams = NWParameters.tcp
                    if let ipOpts = tcpParams.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                        ipOpts.version = .v4
                    }
                    let conn = NWConnection(to: result.endpoint, using: tcpParams)
                    lock.lock()
                    if finished { lock.unlock(); return }
                    activeConnections.append(conn)
                    lock.unlock()
                    conn.stateUpdateHandler = { state in
                        if case .ready = state,
                           let remote = conn.currentPath?.remoteEndpoint,
                           case .hostPort(let host, let port) = remote {
                            if case .ipv4(let ipv4) = host {
                                let ip = ipv4.debugDescription.components(separatedBy: "%").first ?? ""
                                if !ip.isEmpty && !ip.contains(":") {
                                    complete(DiscoveryHit(url: "http://\(ip):\(port.rawValue)", externalURL: nil))
                                }
                            } else {
                                let hostStr = "\(host)".components(separatedBy: "%").first ?? ""
                                if !hostStr.isEmpty && !hostStr.contains(":") {
                                    complete(DiscoveryHit(url: "http://\(hostStr):\(port.rawValue)", externalURL: nil))
                                }
                            }
                        }
                    }
                    conn.start(queue: queue)
                }
            }

            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                complete(nil)
            }
        }
    }
}
