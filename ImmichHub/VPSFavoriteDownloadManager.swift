import Foundation
import UIKit

enum PendingVPSDownloadStatus: String, Codable {
    case queued          // Waiting for LAN or download slot
    case downloading     // Actively downloading original over LAN
    case pendingDelete   // Local copy 100% verified on disk; waiting to remove original from cloud drive
    case retryWait       // Transient error; scheduled for automatic retry
    case failed          // Permanent failure (e.g., cloud 404 missing or corrupt file)

    var label: String {
        switch self {
        case .queued: return "待局域网下载"
        case .downloading: return "下载中…"
        case .pendingDelete: return "已下载·删原图中"
        case .retryWait: return "等待自动重试"
        case .failed: return "下载失败"
        }
    }
}

struct PendingVPSDownloadItem: Identifiable, Hashable, Codable {
    var id: String
    var path: String
    var name: String
    var size: Int64
    var createdAt: TimeInterval
    var updatedAt: TimeInterval
    var status: PendingVPSDownloadStatus
    var localPhotoId: String?
    var attempts: Int
    var nextRetryAt: TimeInterval
    var lastError: String?

    var displayName: String {
        name.isEmpty ? (path as NSString).lastPathComponent : name
    }
}

/// Crash-proof, persistent queue for VPS-mode OpenList favorites:
/// - While on VPS: favorites are queued locally (and marked pending_download on VPS) without uploading to Immich.
/// - As soon as OpenList switches to LAN mode: automatically downloads full originals into LocalDownloadsManager,
///   verifies disk persistence, and ONLY THEN deletes the cloud original via LAN OpenListHub.
/// - Survives app force-quit, background suspension, network drops, and transient cloud errors with safe resumption.
@MainActor
final class VPSFavoriteDownloadManager: ObservableObject {
    static let shared = VPSFavoriteDownloadManager()

    @Published private(set) var items: [PendingVPSDownloadItem] = []
    @Published private(set) var isDownloading = false
    @Published private(set) var recentCompletedCount = 0

    private let storeURL: URL
    private let maxConcurrent = 2

    private var workerTasks: [String: Task<Void, Never>] = [:]
    private var retryTimerTask: Task<Void, Never>?
    private var vpsPullTask: Task<Void, Never>?
    private var lastVPSPullAt: Date = .distantPast
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private weak var latestSettings: HubSettings?

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("ImmichHubDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storeURL = dir.appendingPathComponent("pending_vps_downloads.json")
        loadAndRecoverFromDisk()
    }

    var activeCount: Int {
        items.filter { $0.status != .failed }.count
    }

    var failedCount: Int {
        items.filter { $0.status == .failed }.count
    }

    var retryWaitCount: Int {
        items.filter { $0.status == .retryWait }.count
    }

    var totalPendingCount: Int {
        items.count
    }

    // MARK: - Persistence & Crash Recovery

    private func loadAndRecoverFromDisk() {
        guard let data = try? Data(contentsOf: storeURL),
              var decoded = try? JSONDecoder().decode([PendingVPSDownloadItem].self, from: data) else {
            items = []
            return
        }
        var changed = false
        for i in decoded.indices {
            if decoded[i].status == .downloading {
                // App was killed or suspended mid-download: promote to pendingDelete if local file was saved, else re-queue!
                if let lid = decoded[i].localPhotoId, LocalDownloadsManager.shared.containsPhoto(id: lid) {
                    decoded[i].status = .pendingDelete
                } else {
                    decoded[i].localPhotoId = nil
                    decoded[i].status = .queued
                    decoded[i].nextRetryAt = 0
                }
                changed = true
            } else if decoded[i].status == .pendingDelete {
                // Verify the local copy still exists before deleting cloud original!
                if let lid = decoded[i].localPhotoId, !LocalDownloadsManager.shared.containsPhoto(id: lid) {
                    decoded[i].localPhotoId = nil
                    decoded[i].status = .queued
                    decoded[i].nextRetryAt = 0
                    changed = true
                }
            } else if decoded[i].status == .retryWait {
                // Fresh app launch: reset backoff so it retries immediately once on LAN!
                decoded[i].nextRetryAt = 0
                changed = true
            }
        }
        items = decoded
        if changed {
            persistSync()
        }
    }

    private func persistSync() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    // MARK: - Queue Mutations

    func enqueue(item: OpenListItem) {
        let now = Date().timeIntervalSince1970
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].updatedAt = now
            if items[idx].status == .failed {
                items[idx].status = .queued
                items[idx].attempts = 0
                items[idx].nextRetryAt = 0
                items[idx].lastError = nil
            }
            if items[idx].path.isEmpty && !item.path.isEmpty {
                items[idx].path = item.path
            }
            persistSync()
            return
        }
        let entry = PendingVPSDownloadItem(
            id: item.id,
            path: item.path,
            name: item.displayName,
            size: item.size ?? 0,
            createdAt: now,
            updatedAt: now,
            status: .queued,
            localPhotoId: nil,
            attempts: 0,
            nextRetryAt: 0,
            lastError: nil
        )
        items.append(entry)
        persistSync()
    }

    func mergeFromVPSTasks(_ tasks: [OpenListFavoriteTask]) {
        guard !tasks.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        var changed = false
        for t in tasks where t.status == "pending_download" {
            if !items.contains(where: { $0.id == t.id }) {
                items.append(PendingVPSDownloadItem(
                    id: t.id,
                    path: t.path,
                    name: t.name,
                    size: t.size ?? 0,
                    createdAt: TimeInterval(t.created_at ?? Int64(now)),
                    updatedAt: now,
                    status: .queued,
                    localPhotoId: nil,
                    attempts: 0,
                    nextRetryAt: 0,
                    lastError: nil
                ))
                changed = true
            }
        }
        if changed {
            persistSync()
        }
    }

    func removeItem(id: String) {
        workerTasks[id]?.cancel()
        workerTasks.removeValue(forKey: id)
        items.removeAll { $0.id == id }
        persistSync()
        updateDownloadingFlag()
    }

    func clearFailed() {
        items.removeAll { $0.status == .failed }
        persistSync()
    }

    func retryAllNow(settings: HubSettings) {
        let now = Date().timeIntervalSince1970
        var changed = false
        for i in items.indices {
            if items[i].status == .failed || items[i].status == .retryWait {
                if let lid = items[i].localPhotoId, LocalDownloadsManager.shared.containsPhoto(id: lid) {
                    items[i].status = .pendingDelete
                } else {
                    items[i].status = .queued
                    items[i].localPhotoId = nil
                }
                items[i].attempts = 0
                items[i].nextRetryAt = 0
                items[i].lastError = nil
                items[i].updatedAt = now
                changed = true
            }
        }
        if changed {
            persistSync()
        }
        triggerIfLANReady(settings: settings, forceResetBackoff: true)
    }

    // MARK: - Automatic LAN Sync & Resumption

    /// Triggers automatic LAN download + cloud deletion strictly when OpenList is in LAN mode.
    /// Safe to call repeatedly on route switches, foreground resumes, and network changes.
    func triggerIfLANReady(settings: HubSettings, forceResetBackoff: Bool = false) {
        latestSettings = settings
        guard settings.olActiveRoute == .lan else {
            // Not in LAN mode (e.g. VPS mode or offline): stop retry timer so zero background power is burned!
            retryTimerTask?.cancel()
            retryTimerTask = nil
            return
        }
        let lanBase = HubSettings.normalizeURL(settings.olActiveURL.isEmpty ? settings.hubLANURL : settings.olActiveURL)
        guard !lanBase.isEmpty else { return }

        if forceResetBackoff {
            var changed = false
            for i in items.indices where items[i].status == .retryWait {
                items[i].nextRetryAt = 0
                changed = true
            }
            if changed {
                persistSync()
            }
        }

        // Best-effort sync any pending_download items from VPS that might have been missed if app crashed mid-favorite
        let vpsURL = HubSettings.normalizeURL(settings.olVPSURL)
        let vpsTok = settings.olVPSToken
        if !vpsURL.isEmpty && Date().timeIntervalSince(lastVPSPullAt) > 20 && vpsPullTask == nil {
            lastVPSPullAt = Date()
            vpsPullTask = Task { [weak self] in
                let remote = await OpenListAPI.shared.fetchPendingDownloadsFromVPS(vpsBaseURL: vpsURL, vpsToken: vpsTok)
                await MainActor.run {
                    guard let self else { return }
                    self.vpsPullTask = nil
                    if !remote.isEmpty {
                        self.mergeFromVPSTasks(remote)
                        self.pumpQueue(settings: settings)
                    }
                }
            }
        }

        pumpQueue(settings: settings)
    }

    private func pumpQueue(settings: HubSettings) {
        guard settings.olActiveRoute == .lan else {
            updateDownloadingFlag()
            return
        }
        let lanBase = HubSettings.normalizeURL(settings.olActiveURL.isEmpty ? settings.hubLANURL : settings.olActiveURL)
        guard !lanBase.isEmpty else {
            updateDownloadingFlag()
            return
        }

        let now = Date().timeIntervalSince1970
        while workerTasks.count < maxConcurrent {
            guard let nextIdx = items.firstIndex(where: { item in
                guard workerTasks[item.id] == nil else { return false }
                switch item.status {
                case .queued, .pendingDelete:
                    return true
                case .retryWait:
                    return item.nextRetryAt <= now
                case .downloading, .failed:
                    return false
                }
            }) else {
                break
            }

            let target = items[nextIdx]
            startWorker(for: target, lanBase: lanBase, settings: settings)
        }

        updateDownloadingFlag()
        scheduleNextRetryTimerIfNeeded(settings: settings)
    }

    private func startWorker(for snapshot: PendingVPSDownloadItem, lanBase: String, settings: HubSettings) {
        ensureBackgroundTaskActive()
        let isDeleteOnly = (snapshot.status == .pendingDelete && snapshot.localPhotoId != nil && LocalDownloadsManager.shared.containsPhoto(id: snapshot.localPhotoId!))
        if !isDeleteOnly {
            updateItem(id: snapshot.id) {
                $0.status = .downloading
                $0.lastError = nil
                $0.updatedAt = Date().timeIntervalSince1970
            }
        }

        let vpsURL = HubSettings.normalizeURL(settings.olVPSURL)
        let vpsTok = settings.olVPSToken

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSingleItem(
                id: snapshot.id,
                path: snapshot.path,
                name: snapshot.displayName,
                existingLocalId: isDeleteOnly ? snapshot.localPhotoId : nil,
                lanBase: lanBase,
                vpsURL: vpsURL,
                vpsToken: vpsTok,
                settings: settings
            )
        }
        workerTasks[snapshot.id] = task
        updateDownloadingFlag()
    }

    private func runSingleItem(
        id: String,
        path: String,
        name: String,
        existingLocalId: String?,
        lanBase: String,
        vpsURL: String,
        vpsToken: String,
        settings: HubSettings
    ) async {
        defer {
            workerTasks.removeValue(forKey: id)
            updateDownloadingFlag()
            if workerTasks.isEmpty {
                endBackgroundTaskIfNeeded()
            }
            if settings.olActiveRoute == .lan {
                pumpQueue(settings: settings)
            }
        }

        var localPhotoId = existingLocalId

        // Step 1: Download full original from LAN OpenListHub & verify disk save in LocalDownloadsManager
        if localPhotoId == nil {
            do {
                let (rawData, mime) = try await OpenListAPI.shared.downloadOriginalFromLAN(
                    lanBaseURL: lanBase,
                    fileId: id,
                    remotePath: path
                )
                if Task.isCancelled {
                    resetInterruptedDownload(id: id)
                    return
                }
                let saved = try await LocalDownloadsManager.shared.saveDownload(
                    data: rawData,
                    suggestedName: name,
                    mime: mime,
                    source: "网盘收藏"
                )
                localPhotoId = saved.id
                // Persist pendingDelete + localPhotoId BEFORE touching cloud original -> zero duplicate downloads & zero data loss!
                updateItem(id: id) {
                    $0.localPhotoId = saved.id
                    $0.status = .pendingDelete
                    $0.attempts = 0
                    $0.nextRetryAt = 0
                    $0.lastError = nil
                    $0.updatedAt = Date().timeIntervalSince1970
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    resetInterruptedDownload(id: id)
                    return
                }
                handleStepFailure(id: id, error: error, duringDelete: false)
                return
            }
        }

        // Step 2: Local copy is 100% safe on iPhone disk -> now delete original from 123Pan via LAN OpenListHub!
        do {
            _ = try await OpenListAPI.shared.removeCloudFileOnLAN(
                lanBaseURL: lanBase,
                fileId: id,
                remotePath: path
            )
            // Best-effort notify VPS immediately (tombstone sync also backs this up automatically)
            if !vpsURL.isEmpty {
                Task.detached(priority: .utility) {
                    await OpenListAPI.shared.markDownloadedOnVPS(vpsBaseURL: vpsURL, vpsToken: vpsToken, ids: [id])
                }
            }
            items.removeAll { $0.id == id }
            recentCompletedCount += 1
            persistSync()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                // Keep .pendingDelete intact so next resume finishes deleting without re-downloading!
                return
            }
            handleStepFailure(id: id, error: error, duringDelete: true)
        }
    }

    private func resetInterruptedDownload(id: String) {
        updateItem(id: id) {
            if let lid = $0.localPhotoId, LocalDownloadsManager.shared.containsPhoto(id: lid) {
                $0.status = .pendingDelete
            } else {
                $0.status = .queued
                $0.localPhotoId = nil
            }
            $0.nextRetryAt = 0
            $0.updatedAt = Date().timeIntervalSince1970
        }
    }

    private func handleStepFailure(id: String, error: Error, duringDelete: Bool) {
        let now = Date().timeIntervalSince1970
        // Permanent errors on download -> do NOT spin-loop or delete cloud file!
        if !duringDelete {
            if case HubAPIError.corruptImage(let reason) = error {
                updateItem(id: id) {
                    $0.status = .failed
                    $0.lastError = "文件损坏（已保留网盘原图）: \(reason)"
                    $0.updatedAt = now
                }
                return
            }
            if case HubAPIError.httpError(let code, _) = error, code == 404 {
                updateItem(id: id) {
                    $0.status = .failed
                    $0.lastError = "网盘原图已不存在"
                    $0.updatedAt = now
                }
                return
            }
        }

        // Transient error -> exponential backoff auto-retry
        updateItem(id: id) {
            $0.attempts += 1
            let backoff: TimeInterval
            switch $0.attempts {
            case 1: backoff = 15
            case 2: backoff = 30
            case 3: backoff = 60
            case 4: backoff = 120
            default: backoff = 300
            }
            $0.status = .retryWait
            $0.nextRetryAt = now + backoff
            let prefix = duringDelete ? "已下载到本机，删网盘原图将重试" : "下载失败将自动重试"
            $0.lastError = "\(prefix)（第\($0.attempts)次）: \(error.localizedDescription)"
            $0.updatedAt = now
        }
    }

    private func updateItem(id: String, mutate: (inout PendingVPSDownloadItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        persistSync()
    }

    private func updateDownloadingFlag() {
        isDownloading = !workerTasks.isEmpty
    }

    private func scheduleNextRetryTimerIfNeeded(settings: HubSettings) {
        retryTimerTask?.cancel()
        retryTimerTask = nil
        guard settings.olActiveRoute == .lan else { return }
        let waiting = items.filter { $0.status == .retryWait && workerTasks[$0.id] == nil }
        guard let earliest = waiting.map({ $0.nextRetryAt }).min() else { return }
        let delay = max(1.0, min(300.0, earliest - Date().timeIntervalSince1970))
        retryTimerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, let st = self.latestSettings else { return }
                self.pumpQueue(settings: st)
            }
        }
    }

    // MARK: - iOS Background Grace Time

    private func ensureBackgroundTaskActive() {
        guard bgTaskId == .invalid else { return }
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "ImmichHubVPSDownload") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Background time about to expire -> cancel in-flight tasks cleanly so they resume on next foreground!
                for (_, task) in self.workerTasks {
                    task.cancel()
                }
                self.endBackgroundTaskIfNeeded()
            }
        }
    }

    private func endBackgroundTaskIfNeeded() {
        guard bgTaskId != .invalid else { return }
        let id = bgTaskId
        bgTaskId = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
}
