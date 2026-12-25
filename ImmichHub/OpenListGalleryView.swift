import SwiftUI
import UIKit

// MARK: - OpenList Async Image Tile

struct OpenListAsyncImage: View {
    let fileId: String
    let mode: String // "thumb" | "preview" | "original"
    var reloadToken: Int = 0
    var contentMode: ContentMode = .fill
    var onMissingFile: ((String) -> Void)? = nil

    @EnvironmentObject var settings: HubSettings
    @State private var image: UIImage?
    @State private var failed = false
    @State private var corruptReason: String?
    @State private var loadedKey = ""

    var body: some View {
        ZStack {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.18)))
            } else if corruptReason != nil {
                ZStack {
                    LinearGradient(
                        colors: [Color.orange.opacity(0.22), Color.red.opacity(0.24)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    VStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.25))
                        Text("坏图")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.45))
                    }
                }
            } else if failed {
                ZStack {
                    Color.white.opacity(0.05)
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.white.opacity(0.45))
                }
                .onTapGesture {
                    failed = false
                    Task { await load() }
                }
            } else {
                ZStack {
                    Color.white.opacity(0.06)
                    ProgressView()
                        .tint(.white.opacity(0.4))
                        .scaleEffect(0.75)
                }
            }
        }
        .task(id: "\(fileId)|\(mode)|\(reloadToken)|\(settings.olActiveURL)") {
            await load()
        }
    }

    private func load() async {
        let curKey = "\(fileId)|\(mode)|\(reloadToken)"
        // If this tile is already loaded for the current fileId/mode/token, don't flash or re-fetch on route updates!
        if image != nil && loadedKey == curKey {
            return
        }
        failed = false
        corruptReason = nil
        do {
            let img = try await OpenListAPI.shared.fetchImage(settings: settings, fileId: fileId, mode: mode)
            if Task.isCancelled { return }
            await MainActor.run {
                self.image = img
                self.loadedKey = curKey
                self.failed = false
                self.corruptReason = nil
            }
        } catch {
            if Task.isCancelled { return }
            if case HubAPIError.corruptImage(let reason) = error {
                await MainActor.run {
                    self.corruptReason = reason
                    self.failed = false
                }
                return
            }
            if case HubAPIError.httpError(let code, _) = error, code == 404 {
                await MainActor.run {
                    self.onMissingFile?(fileId)
                }
                return
            }
            await MainActor.run { self.failed = true }
        }
    }
}

// MARK: - OpenList Main Space View (Random Screening + Virtual Trash)

enum OpenListSubTab: String {
    case random
    case trash
}

private struct OpenListRouteState {
    var items: [OpenListItem] = []
    var trashItems: [OpenListTrashItem] = []
    var trashTotal: Int = 0
    var pendingFavs: Int = 0
    var indexedCount: Int = 0
    var folders: [String] = []
    var cursorId: String = ""
    var viewerIndex: Int = 0
    var hasLoaded: Bool = false
}

struct OpenListSpaceView: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    let onOpenSettings: () -> Void

    @State private var subTab: OpenListSubTab = .random
    @State private var randomItems: [OpenListItem] = []
    @State private var isLoadingRandom = false
    @State private var trashItems: [OpenListTrashItem] = []
    @State private var trashTotal = 0
    @State private var trashSelectMode = false
    @State private var selectedTrashIds: Set<String> = []
    @State private var pendingFavs = 0
    @State private var indexedCount = 0
    @State private var folders: [String] = []
    @State private var scanProgress: OpenListScanProgress?
    @State private var scanPollTask: Task<Void, Never>?
    @State private var refillTask: Task<Void, Never>?
    @State private var isRefilling = false
    @State private var pendingVPSDeleteItems: [OpenListItem] = []
    @State private var vpsDeleteFlushTask: Task<Void, Never>?

    // Strictly isolated per-route (LAN vs VPS) browsing memory & progress so switching routes is 0ms instant
    // and NEVER overwrites or mixes LAN's feed with VPS's feed!
    @State private var routeStates: [String: OpenListRouteState] = [:]
    @State private var activeBucketKey: String = ""
    @AppStorage("olLastCursor_lan") private var savedCursorLAN: String = ""
    @AppStorage("olLastCursor_vps") private var savedCursorVPS: String = ""
    @State private var cursorSyncTask: Task<Void, Never>?
    @State private var pendingScrollTargetId: String?

    @State private var refreshToken = 0
    @State private var hasInitialized = false
    @State private var errorMessage: String?
    @State private var toastMessage: String?

    @State private var viewerOpen = false
    @State private var viewerIsTrash = false
    @State private var viewerIndex = 0

    @State private var showFolderPicker = false
    @State private var showFavoritesSheet = false
    @State private var showEmptyTrashAlert = false
    @State private var showPurgeSelectedAlert = false

    private var gridColumns: [GridItem] {
        let count = max(2, min(4, settings.gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    var body: some View {
        ZStack {
            // Keep both Random & Trash grids mounted so switching 网盘 <-> 回收 never reloads or loses scroll position!
            randomGridView
                .opacity(subTab == .random ? 1 : 0)
                .allowsHitTesting(subTab == .random)
            trashGridView
                .opacity(subTab == .trash ? 1 : 0)
                .allowsHitTesting(subTab == .trash)

            // Top Blur Shield
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.78), location: 0.0),
                        .init(color: .black.opacity(0.32), location: 0.55),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 122)
                .allowsHitTesting(false)
                Spacer()
            }
            .ignoresSafeArea(edges: .top)

            // Floating HUD
            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)

                if let scan = scanProgress, scan.scanning == true {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white).scaleEffect(0.75)
                        Text("正在扫描 \(scan.current_folder ?? "网盘") · 已发现 \(scan.found_images ?? 0) 张")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .liquidGlassCapsule(tint: Color.blue.opacity(0.28))
                    .padding(.top, 8)
                }

                Spacer()

                if let msg = toastMessage {
                    Text(msg)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, subTab == .trash && trashSelectMode ? 12 : 76)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if subTab == .trash && (trashSelectMode || !selectedTrashIds.isEmpty) {
                    trashActionDock
                        .padding(.bottom, 74)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .task {
            guard !hasInitialized else { return }
            hasInitialized = true
            NetworkRouteManager.shared.setOLRouteChangedCallback {
                // Auto LAN <-> VPS switch: snapshot outgoing mode's progress & instantly restore incoming mode's own feed!
                Task {
                    await switchToActiveRouteBucket()
                }
            }
            await NetworkRouteManager.shared.resolveOpenListRoute(settings: settings)
            await switchToActiveRouteBucket()
        }
        .onChange(of: settings.olActiveRoute) { newRoute in
            guard hasInitialized, (newRoute == .lan || newRoute == .vps) else { return }
            let newKey = (newRoute == .vps) ? "vps" : "lan"
            if newKey != activeBucketKey {
                Task { await switchToActiveRouteBucket() }
            }
        }
        .onChange(of: viewerIndex) { newIdx in
            guard viewerOpen, !viewerIsTrash, newIdx >= 0, newIdx < randomItems.count else { return }
            recordOpenListCursor(randomItems[newIdx].id)
        }
        .onChange(of: viewerOpen) { isOpen in
            // CRITICAL: While fullscreen Viewer is active, pause background grid prefetching so 100% of VPS bandwidth
            // and TCP slots serve the Viewer's 24-photo streaming lookahead buffer!
            if isOpen {
                OpenListAPI.shared.gridPrefetchWindow.cancelAll()
            } else {
                flushPendingVPSDeletesNow()
            }
        }
        .onDisappear {
            saveCurrentBucketState()
            flushPendingVPSDeletesNow()
            scanPollTask?.cancel()
            refillTask?.cancel()
        }
        .fullScreenCover(isPresented: $viewerOpen) {
            OpenListViewerView(
                items: viewerIsTrash ? Binding(
                    get: { trashItems.map { $0.toFileItem() } },
                    set: { _ in }
                ) : $randomItems,
                currentIndex: $viewerIndex,
                isTrashMode: viewerIsTrash,
                trashCount: trashTotal,
                pendingFavorites: settings.isOpenListVPS ? max(pendingFavs, vpsDownloads.activeCount) : pendingFavs,
                onClose: {
                    viewerOpen = false
                    Task {
                        if subTab == .trash {
                            await loadTrash()
                        } else {
                            await refreshHealth()
                        }
                    }
                },
                onOpenTrash: {
                    viewerOpen = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        subTab = .trash
                    }
                    Task { await loadTrash() }
                },
                onOpenFavorites: {
                    viewerOpen = false
                    showFavoritesSheet = true
                },
                onRefresh: { Task { await loadRandom(forceRefresh: true) } },
                onDelete: { item in deleteRandomItem(item) },
                onFavorite: { item in favoriteRandomItem(item) },
                onRestore: { item in Task { await restoreTrash(ids: [item.id]) } },
                onPermDelete: { item in Task { await purgeTrash(ids: [item.id], all: false) } },
                onItemReplaced: { oldId, newItem in
                    replaceItem(oldId: oldId, newItem: newItem)
                },
                onItemInserted: { afterIdx, newItem in
                    let pos = min(afterIdx + 1, randomItems.count)
                    randomItems.insert(newItem, at: pos)
                    refreshToken += 1
                    return pos
                },
                onDeferItemToEnd: { targetId in
                    guard let idx = randomItems.firstIndex(where: { $0.id == targetId }), randomItems.count > 1 else { return }
                    let moved = randomItems.remove(at: idx)
                    randomItems.append(moved)
                    if viewerIndex >= randomItems.count {
                        viewerIndex = max(0, randomItems.count - 1)
                    }
                }
            )
            .environmentObject(settings)
        }
        .sheet(isPresented: $showFolderPicker) {
            OpenListFolderPickerSheet(initialSelected: folders) { newFolders in
                Task {
                    do {
                        _ = try await OpenListAPI.shared.setFolders(settings: settings, folders: newFolders, scan: true)
                        await MainActor.run { showToast("已保存目录，后台开始建立索引") }
                        await refreshHealth()
                        startScanPollerIfNeeded()
                    } catch {
                        await MainActor.run { showToast("保存目录失败: \(error.localizedDescription)") }
                    }
                }
            }
            .environmentObject(settings)
        }
        .sheet(isPresented: $showFavoritesSheet) {
            OpenListFavoritesSheet {
                Task { await refreshHealth() }
            }
            .environmentObject(settings)
        }
        .alert("立即彻底删除全部暂存图片？", isPresented: $showEmptyTrashAlert) {
            Button("取消", role: .cancel) {}
            Button("彻底删除", role: .destructive) {
                Task { await purgeTrash(ids: [], all: true) }
            }
        } message: {
            Text("将立刻从网盘永久删除暂存回收站中的全部 \(trashTotal) 张图片，无法恢复。")
        }
        .alert("彻底删除所选图片？", isPresented: $showPurgeSelectedAlert) {
            Button("取消", role: .cancel) {}
            Button("彻底删除", role: .destructive) {
                let ids = Array(selectedTrashIds)
                Task { await purgeTrash(ids: ids, all: false) }
            }
        } message: {
            Text("将立刻从网盘永久删除选中的 \(selectedTrashIds.count) 张图片，无法恢复。")
        }
    }

    // MARK: - Top Bar
    private var topBar: some View {
        HStack(spacing: 6) {
            // Left: Sub-tab Pill (筛选 / 回收站)
            HStack(spacing: 2) {
                subTabButton(title: "网盘", count: randomItems.count, tab: .random)
                subTabButton(title: "回收", count: trashTotal, tab: .trash)
            }
            .padding(3)
            .liquidGlassCapsule()

            Spacer(minLength: 2)

            // Quick route switch menu pill (Auto / LAN / VPS)
            Menu {
                ForEach(OpenListRoutePreference.allCases) { pref in
                    Button {
                        Haptics.light()
                        settings.olRoutePreference = pref
                        Task {
                            await NetworkRouteManager.shared.resolveOpenListRoute(settings: settings, force: true)
                            await switchToActiveRouteBucket()
                        }
                    } label: {
                        HStack {
                            Text(pref.title)
                            if settings.olRoutePreference == pref {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    Haptics.light()
                    settings.olRollingRefill.toggle()
                    showToast(settings.olRollingRefill ? "已开启流动补齐：删/藏后自动末尾补新图" : "已关闭流动补齐")
                    if settings.olRollingRefill { scheduleRollingRefill() }
                } label: {
                    HStack {
                        Label("流动补齐（自动末尾补新图）", systemImage: "infinity")
                        if settings.olRollingRefill {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Button {
                    Haptics.light()
                    showFolderPicker = true
                } label: {
                    Label("选择网盘文件夹 (\(folders.count))", systemImage: "folder.badge.plus")
                }
                Button {
                    Task {
                        try? await OpenListAPI.shared.triggerScan(settings: settings, refresh: false)
                        await MainActor.run { showToast("已开始后台刷新网盘索引") }
                        await refreshHealth()
                        startScanPollerIfNeeded()
                    }
                } label: {
                    Label("重新扫描索引 (\(indexedCount))", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    Haptics.light()
                    showFavoritesSheet = true
                } label: {
                    let displayPending = settings.isOpenListVPS ? max(pendingFavs, vpsDownloads.activeCount) : pendingFavs
                    if settings.isOpenListVPS {
                        Label(displayPending > 0 ? "待局域网下载队列 (\(displayPending))" : "查看待下载队列", systemImage: "arrow.down.circle")
                    } else {
                        Label(displayPending > 0 ? "收藏上传队列 (\(displayPending) 待传)" : "查看收藏上传队列", systemImage: "star.circle")
                    }
                }
                Divider()
                Menu("回收站自动彻底删除时间") {
                    ForEach([5, 15, 30, 60, 180], id: \.self) { mins in
                        Button {
                            Task {
                                try? await OpenListAPI.shared.setTrashTTL(settings: settings, minutes: mins)
                                await MainActor.run {
                                    settings.olTrashTTLMinutes = mins
                                    showToast("回收站超时已设为 \(mins) 分钟")
                                }
                            }
                        } label: {
                            HStack {
                                Text("\(mins) 分钟后彻底删除")
                                if settings.olTrashTTLMinutes == mins {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(olRouteColor)
                        .frame(width: 7, height: 7)
                    Text(olRouteShortLabel)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if pendingFavs > 0 {
                        Text("↑\(pendingFavs)")
                            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                            .foregroundColor(Color(red: 1.0, green: 0.84, blue: 0.04))
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 40)
                .contentShape(Capsule())
                .liquidGlassCapsule()
            }

            if subTab == .random {
                Button {
                    Haptics.light()
                    Task { await loadRandom(forceRefresh: true) }
                } label: {
                    ZStack {
                        if isLoadingRandom {
                            ProgressView().tint(.white).scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isLoadingRandom)
            } else {
                Button {
                    Haptics.light()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        trashSelectMode.toggle()
                        if !trashSelectMode { selectedTrashIds.removeAll() }
                    }
                } label: {
                    Text(trashSelectMode ? "完成" : "多选")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 40)
                        .contentShape(Capsule())
                        .liquidGlassCapsule()
                }
                .buttonStyle(LiquidPressButtonStyle())

                Button {
                    Haptics.medium()
                    showEmptyTrashAlert = true
                } label: {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
            }

            Button {
                Haptics.light()
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())
        }
    }

    private var olRouteColor: Color {
        switch settings.olActiveRoute {
        case .lan: return Color(red: 0.19, green: 0.82, blue: 0.35)
        case .vps: return Color(red: 0.04, green: 0.52, blue: 1.0)
        case .discovering: return .orange
        case .offline: return Color(red: 1.0, green: 0.27, blue: 0.23)
        }
    }

    private var olRouteShortLabel: String {
        switch settings.olActiveRoute {
        case .lan: return "局域网"
        case .vps: return "VPS"
        case .discovering: return "检测中"
        case .offline: return "离线"
        }
    }

    private func subTabButton(title: String, count: Int, tab: OpenListSubTab) -> some View {
        Button {
            Haptics.light()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                subTab = tab
            }
            if tab == .trash {
                Task { await loadTrash() }
            }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.white.opacity(subTab == tab ? 0.24 : 0.10), in: Capsule())
            }
            .foregroundColor(subTab == tab ? .white : .white.opacity(0.62))
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(
                subTab == tab ? AnyShapeStyle(.white.opacity(0.22)) : AnyShapeStyle(.clear),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LiquidPressButtonStyle(scale: 0.95))
    }

    // MARK: - Random Grid
    private var randomGridView: some View {
        ScrollView {
            if let err = errorMessage, randomItems.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 40, weight: .light))
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.76))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重新检测") {
                            Task {
                                await NetworkRouteManager.shared.resolveOpenListRoute(settings: settings, force: true)
                                await refreshAll()
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(tint: .blue.opacity(0.35))
                        .buttonStyle(LiquidPressButtonStyle())

                        Button("设置") { onOpenSettings() }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule()
                            .buttonStyle(LiquidPressButtonStyle())
                    }
                }
                .padding(.top, 140)
                .padding(.horizontal, 28)
            } else if randomItems.isEmpty && !isLoadingRandom {
                VStack(spacing: 16) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 42, weight: .light))
                        .foregroundColor(.white.opacity(0.45))
                    Text(indexedCount == 0 ? "尚未选择网盘图片文件夹" : "当前批次已筛选完毕")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.85))
                    Text(indexedCount == 0 ? "选择 123 网盘中的图片目录（推荐 /123pan/...），建好索引后即可极速纯随机筛选" : "轻点下方按钮抽取下一批随机图片")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("选择文件夹") {
                            Haptics.light()
                            showFolderPicker = true
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(tint: .blue.opacity(0.35))
                        .buttonStyle(LiquidPressButtonStyle())

                        if indexedCount > 0 {
                            Button("抽取下一批") {
                                Task { await loadRandom(forceRefresh: true) }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(tint: .green.opacity(0.35))
                            .buttonStyle(LiquidPressButtonStyle())
                        }
                    }
                }
                .padding(.top, 140)
                .padding(.horizontal, 30)
            } else {
                ScrollViewReader { proxy in
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(Array(randomItems.enumerated()), id: \.element.id) { idx, item in
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(
                                    OpenListAsyncImage(fileId: item.id, mode: "thumb", reloadToken: refreshToken, contentMode: .fill) { missingId in
                                        // Ghost file already deleted on the peer node & evicted by server -> cleanly drop & refill!
                                        randomItems.removeAll { $0.id == missingId }
                                        scheduleRollingRefill()
                                    }
                                    .allowsHitTesting(false)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.7)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .id(item.id)
                                .onTapGesture {
                                    Haptics.light()
                                    viewerIsTrash = false
                                    viewerIndex = idx
                                    recordOpenListCursor(item.id)
                                    viewerOpen = true
                                }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 64)
                    .padding(.bottom, 96)
                    .onChange(of: pendingScrollTargetId) { target in
                        guard let id = target, !id.isEmpty else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            proxy.scrollTo(id, anchor: .center)
                            pendingScrollTargetId = nil
                        }
                    }
                }
            }
        }
        .refreshable {
            await NetworkRouteManager.shared.resolveOpenListRoute(settings: settings)
            await refreshAll()
        }
    }

    // MARK: - Virtual Trash Grid
    private var trashGridView: some View {
        ScrollView {
            if trashItems.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 42, weight: .light))
                        .foregroundColor(.white.opacity(0.35))
                    Text("网盘暂存回收站为空")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.6))
                    Text("删除的图片会在此暂存 \(settings.olTrashTTLMinutes) 分钟防误删，超时未恢复自动彻底删除")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.42))
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 150)
                .padding(.horizontal, 30)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(Array(trashItems.enumerated()), id: \.element.id) { idx, item in
                        let selected = selectedTrashIds.contains(item.id)
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(
                                OpenListAsyncImage(fileId: item.id, mode: "thumb", reloadToken: refreshToken, contentMode: .fill) { missingId in
                                    // Ghost file already deleted on the peer node & evicted by server -> cleanly drop & refill!
                                    randomItems.removeAll { $0.id == missingId }
                                    scheduleRollingRefill()
                                }
                                .allowsHitTesting(false)
                            )
                            .overlay(alignment: .bottomLeading) {
                                Text(item.remainingBadge)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.black.opacity(0.65), in: Capsule())
                                    .padding(6)
                            }
                            .overlay(alignment: .topTrailing) {
                                if trashSelectMode {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22))
                                        .foregroundStyle(selected ? .white : .white.opacity(0.7), selected ? Color.blue : Color.black.opacity(0.45))
                                        .padding(7)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(selected ? Color.blue : .white.opacity(0.08), lineWidth: selected ? 2.5 : 0.7)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .onTapGesture {
                                Haptics.light()
                                if trashSelectMode {
                                    if selected { selectedTrashIds.remove(item.id) }
                                    else { selectedTrashIds.insert(item.id) }
                                } else {
                                    viewerIsTrash = true
                                    viewerIndex = idx
                                    viewerOpen = true
                                }
                            }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 64)
                .padding(.bottom, 140)
            }
        }
        .refreshable {
            await loadTrash()
        }
    }

    private var trashActionDock: some View {
        HStack(spacing: 4) {
            Button {
                Haptics.light()
                if selectedTrashIds.count == trashItems.count {
                    selectedTrashIds.removeAll()
                } else {
                    selectedTrashIds = Set(trashItems.map { $0.id })
                }
            } label: {
                Text(selectedTrashIds.count == trashItems.count ? "全不选" : "全选")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())

            GlassDivider()

            Button {
                let ids = Array(selectedTrashIds)
                guard !ids.isEmpty else { return }
                Task { await restoreTrash(ids: ids) }
            } label: {
                Label("恢复 (\(selectedTrashIds.count))", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)

            GlassDivider()

            Button {
                guard !selectedTrashIds.isEmpty else { return }
                showPurgeSelectedAlert = true
            } label: {
                Label("彻底删", systemImage: "trash.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)
        }
        .padding(.horizontal, 6)
        .frame(height: 54)
        .liquidGlassCapsule()
    }

    // MARK: - Per-Route Independent State Vault (LAN vs VPS) & Progress Sync

    private func currentRouteBucketKey() -> String {
        if settings.olActiveRoute == .vps || settings.isOpenListVPS { return "vps" }
        if settings.olActiveRoute == .lan || settings.isOpenListLAN { return "lan" }
        return ""
    }

    private func localCursor(for key: String) -> String {
        key == "vps" ? savedCursorVPS : savedCursorLAN
    }

    private func setLocalCursor(_ id: String, for key: String) {
        if key == "vps" {
            savedCursorVPS = id
        } else if key == "lan" {
            savedCursorLAN = id
        }
    }

    private func saveCurrentBucketState() {
        guard !activeBucketKey.isEmpty else { return }
        let curId: String
        if viewerIndex >= 0 && viewerIndex < randomItems.count {
            curId = randomItems[viewerIndex].id
        } else {
            curId = localCursor(for: activeBucketKey)
        }
        routeStates[activeBucketKey] = OpenListRouteState(
            items: randomItems,
            trashItems: trashItems,
            trashTotal: trashTotal,
            pendingFavs: pendingFavs,
            indexedCount: indexedCount,
            folders: folders,
            cursorId: curId,
            viewerIndex: viewerIndex,
            hasLoaded: !randomItems.isEmpty || (routeStates[activeBucketKey]?.hasLoaded ?? false)
        )
    }

    private func recordOpenListCursor(_ fileId: String) {
        guard !fileId.isEmpty else { return }
        let key = activeBucketKey.isEmpty ? currentRouteBucketKey() : activeBucketKey
        guard !key.isEmpty else { return }
        setLocalCursor(fileId, for: key)
        if var st = routeStates[key] {
            st.cursorId = fileId
            routeStates[key] = st
        }
        let s = settings
        let delayNs: UInt64 = s.isOpenListVPS ? 2_000_000_000 : 500_000_000
        cursorSyncTask?.cancel()
        cursorSyncTask = Task {
            try? await Task.sleep(nanoseconds: delayNs)
            if Task.isCancelled { return }
            await OpenListAPI.shared.saveProgress(settings: s, cursorId: fileId)
        }
    }

    @MainActor
    private func switchToActiveRouteBucket() async {
        let newKey = currentRouteBucketKey()
        guard !newKey.isEmpty else {
            await refreshHealth()
            return
        }
        if newKey == "lan" {
            VPSFavoriteDownloadManager.shared.triggerIfLANReady(settings: settings, forceResetBackoff: true)
        }

        let switched = (newKey != activeBucketKey)
        if switched {
            // Cancel in-flight prefetches/refills targeting the outgoing server BEFORE swapping!
            OpenListAPI.shared.gridPrefetchWindow.cancelAll()
            OpenListAPI.shared.viewerPrefetchWindow.cancelAll()
            refillTask?.cancel()
            scanPollTask?.cancel()
            saveCurrentBucketState()
            activeBucketKey = newKey

            if let saved = routeStates[newKey], saved.hasLoaded, !saved.items.isEmpty {
                // 0ms INSTANT restore of incoming route's remembered list & browsing position!
                randomItems = saved.items
                trashItems = saved.trashItems
                trashTotal = saved.trashTotal
                pendingFavs = saved.pendingFavs
                indexedCount = saved.indexedCount
                folders = saved.folders
                errorMessage = nil
                let targetCursor = !saved.cursorId.isEmpty ? saved.cursorId : localCursor(for: newKey)
                if !targetCursor.isEmpty, let idx = saved.items.firstIndex(where: { $0.id == targetCursor }) {
                    viewerIndex = idx
                    if !viewerOpen { pendingScrollTargetId = targetCursor }
                } else {
                    viewerIndex = min(saved.viewerIndex, max(0, saved.items.count - 1))
                }
                refreshToken += 1
                preloadOpenListItems(saved.items, limit: 8)
                await refreshHealth()
                startScanPollerIfNeeded()
                return
            }

            // First time entering this route in this app session -> clear outgoing list so we NEVER request old-route IDs on new server!
            randomItems = []
            trashItems = []
            viewerIndex = 0
            errorMessage = nil
            refreshToken += 1
        }

        await refreshHealth()
        if randomItems.isEmpty {
            await loadRandom(forceRefresh: false)
        }
        startScanPollerIfNeeded()
    }

    // MARK: - Actions

    private func refreshAll() async {
        await refreshHealth()
        if subTab == .trash {
            await loadTrash()
        } else {
            await loadRandom(forceRefresh: true)
        }
        startScanPollerIfNeeded()
    }

    private func refreshHealth() async {
        guard !settings.olNormalizedBaseURL.isEmpty else {
            await MainActor.run {
                errorMessage = "未配置 OpenList 服务地址（局域网自动发现或填写 VPS 地址）"
            }
            return
        }
        let expectedKey = currentRouteBucketKey()
        do {
            let h = try await OpenListAPI.shared.health(settings: settings)
            await MainActor.run {
                guard activeBucketKey.isEmpty || expectedKey == activeBucketKey else { return }
                trashTotal = h.trash_count ?? 0
                pendingFavs = h.pending_favorites ?? 0
                indexedCount = h.indexed_count ?? 0
                folders = h.folders ?? []
                scanProgress = h.scan
                if let srvCursor = h.cursor_id, !srvCursor.isEmpty, !expectedKey.isEmpty {
                    setLocalCursor(srvCursor, for: expectedKey)
                }
                if let ttl = h.trash_ttl_minutes, ttl >= 1 {
                    settings.olTrashTTLMinutes = ttl
                }
                settings.olMattingAvailable = settings.isOpenListLAN && (h.matting_available ?? true)
                errorMessage = nil
                saveCurrentBucketState()
            }
        } catch {
            await MainActor.run {
                errorMessage = "连接网盘服务失败: \(error.localizedDescription)"
            }
        }
    }

    private func startScanPollerIfNeeded() {
        guard scanProgress?.scanning == true else { return }
        scanPollTask?.cancel()
        scanPollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await refreshHealth()
                if scanProgress?.scanning != true {
                    if randomItems.isEmpty && indexedCount > 0 {
                        await loadRandom()
                    }
                    break
                }
            }
        }
    }

    private func preloadOpenListItems(_ items: [OpenListItem], limit: Int = 8) {
        guard !items.isEmpty else { return }
        let s = settings
        // Preload the EXACT variant the Viewer will display (VPS -> preview, LAN -> original) concurrently!
        let mode = s.isOpenListVPS ? "preview" : "original"
        let cap = min(limit, 8)
        let conc = 3
        let targetIds = Array(items.prefix(cap)).map { $0.id }
        OpenListAPI.shared.gridPrefetchWindow.update(ids: targetIds, mode: mode, settings: s, maxConcurrent: conc)
    }

    private func loadRandom(forceRefresh: Bool = false) async {
        guard !settings.olNormalizedBaseURL.isEmpty else {
            await MainActor.run { errorMessage = "请先在设置中配置 VPS 网盘地址或连接家庭局域网" }
            return
        }
        let targetKey = currentRouteBucketKey()
        await MainActor.run { isLoadingRandom = true; errorMessage = nil }
        do {
            let list = try await OpenListAPI.shared.fetchRandom(settings: settings, count: settings.randomCount, forceRefresh: forceRefresh)
            await MainActor.run {
                // Guard against stale response if user switched LAN <-> VPS mid-request!
                guard targetKey.isEmpty || activeBucketKey.isEmpty || targetKey == activeBucketKey else {
                    isLoadingRandom = false
                    return
                }
                if activeBucketKey.isEmpty && !targetKey.isEmpty {
                    activeBucketKey = targetKey
                }
                randomItems = list
                isLoadingRandom = false
                refreshToken += 1
                if forceRefresh {
                    viewerIndex = 0
                    if let first = list.first {
                        recordOpenListCursor(first.id)
                    }
                } else {
                    let savedCur = localCursor(for: activeBucketKey)
                    if !savedCur.isEmpty, let matchIdx = list.firstIndex(where: { $0.id == savedCur }) {
                        viewerIndex = matchIdx
                        if !viewerOpen { pendingScrollTargetId = savedCur }
                    } else if viewerIndex >= list.count {
                        viewerIndex = 0
                    }
                }
                saveCurrentBucketState()
            }
            let startIdx = await MainActor.run { viewerIndex }
            let slice = startIdx > 0 && startIdx < list.count ? Array(list[startIdx...]) : list
            preloadOpenListItems(slice, limit: 8)
        } catch {
            await MainActor.run {
                isLoadingRandom = false
                errorMessage = "加载网盘随机图失败: \(error.localizedDescription)"
            }
        }
    }

    private func loadTrash() async {
        do {
            let resp = try await OpenListAPI.shared.fetchTrash(settings: settings)
            await MainActor.run {
                trashItems = resp.items ?? []
                trashTotal = resp.total ?? trashItems.count
                if let ttl = resp.trash_ttl_minutes, ttl >= 1 {
                    settings.olTrashTTLMinutes = ttl
                }
            }
        } catch {
            await MainActor.run { showToast("加载回收站失败: \(error.localizedDescription)") }
        }
    }

    private func deleteRandomItem(_ item: OpenListItem) {
        let prevIndex = randomItems.firstIndex(where: { $0.id == item.id })
        randomItems.removeAll { $0.id == item.id }
        if viewerOpen && !viewerIsTrash {
            if randomItems.isEmpty { viewerOpen = false }
            else if viewerIndex >= randomItems.count { viewerIndex = randomItems.count - 1 }
        }
        saveCurrentBucketState()
        scheduleRollingRefill()

        // In VPS mode, coalesce rapid consecutive deletes (350ms window) into a single batched POST /delete
        // so screening at 2 photos/sec doesn't flood cross-border TCP sockets!
        if settings.isOpenListVPS {
            if !pendingVPSDeleteItems.contains(where: { $0.id == item.id }) {
                pendingVPSDeleteItems.append(item)
            }
            trashTotal += 1
            vpsDeleteFlushTask?.cancel()
            vpsDeleteFlushTask = Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                if Task.isCancelled { return }
                await MainActor.run {
                    flushPendingVPSDeletesNow()
                }
            }
            return
        }

        let s = settings
        Task {
            var lastErr: Error?
            let backoffs: [UInt64] = [600_000_000, 1_500_000_000]
            for attempt in 0..<3 {
                do {
                    let res = try await OpenListAPI.shared.softDelete(settings: s, ids: [item.id])
                    await MainActor.run {
                        trashTotal = res.trash_count ?? (trashTotal + 1)
                        showToast("已暂存回收站（\(res.trash_ttl_minutes ?? s.olTrashTTLMinutes) 分钟后彻底删）")
                    }
                    return
                } catch {
                    lastErr = error
                    if attempt < backoffs.count {
                        try? await Task.sleep(nanoseconds: backoffs[attempt])
                    }
                }
            }
            // All retries failed: restore the item back into the list so it NEVER silently vanishes without entering Trash!
            await MainActor.run {
                if !randomItems.contains(where: { $0.id == item.id }) {
                    let pos = min(prevIndex ?? 0, randomItems.count)
                    randomItems.insert(item, at: pos)
                }
                showToast("移入回收站失败（已还原）: \(lastErr?.localizedDescription ?? "网络异常")")
            }
        }
    }

    private func flushPendingVPSDeletesNow() {
        vpsDeleteFlushTask?.cancel()
        vpsDeleteFlushTask = nil
        let batch = pendingVPSDeleteItems
        guard !batch.isEmpty else { return }
        pendingVPSDeleteItems.removeAll()

        let ids = batch.map { $0.id }
        let s = settings
        Task {
            var lastErr: Error?
            let backoffs: [UInt64] = [600_000_000, 1_500_000_000]
            for attempt in 0..<3 {
                do {
                    let res = try await OpenListAPI.shared.softDelete(settings: s, ids: ids)
                    await MainActor.run {
                        if let tc = res.trash_count {
                            trashTotal = tc
                        }
                    }
                    return
                } catch {
                    lastErr = error
                    if attempt < backoffs.count {
                        try? await Task.sleep(nanoseconds: backoffs[attempt])
                    }
                }
            }
            // All retries failed: restore items so nothing is silently lost!
            await MainActor.run {
                let existing = Set(randomItems.map { $0.id })
                let toRestore = batch.filter { !existing.contains($0.id) }
                if !toRestore.isEmpty {
                    randomItems.insert(contentsOf: toRestore, at: 0)
                }
                trashTotal = max(0, trashTotal - toRestore.count)
                showToast("移入回收站失败（已还原 \(toRestore.count) 张）: \(lastErr?.localizedDescription ?? "网络异常")")
            }
        }
    }

    private func favoriteRandomItem(_ item: OpenListItem) {
        let isVPS = settings.isOpenListVPS
        randomItems.removeAll { $0.id == item.id }
        if viewerOpen && !viewerIsTrash {
            if randomItems.isEmpty { viewerOpen = false }
            else if viewerIndex >= randomItems.count { viewerIndex = randomItems.count - 1 }
        }
        saveCurrentBucketState()
        scheduleRollingRefill()

        if isVPS {
            // VPS mode: DO NOT upload directly to Immich! Persist to local LAN auto-download queue immediately,
            // and mark pending_download on VPS so it never appears again in VPS random browsing.
            VPSFavoriteDownloadManager.shared.enqueue(item: item)
            Haptics.success()
            showToast("已收藏：切回局域网后自动下载并删原图")
            Task {
                do {
                    let pend = try await OpenListAPI.shared.favorite(settings: settings, id: item.id)
                    await MainActor.run {
                        pendingFavs = max(pend, vpsDownloads.activeCount)
                    }
                } catch {
                    // Already persisted locally in VPSFavoriteDownloadManager so LAN auto-download will still run!
                }
            }
            return
        }

        Task {
            do {
                let pend = try await OpenListAPI.shared.favorite(settings: settings, id: item.id)
                await MainActor.run {
                    pendingFavs = pend
                    Haptics.success()
                    showToast("已收藏：正上传本地 Immich 并删原图")
                }
            } catch {
                await MainActor.run { showToast("收藏失败: \(error.localizedDescription)") }
            }
        }
    }

    private func scheduleRollingRefill() {
        guard settings.olRollingRefill else { return }
        let target = max(10, settings.randomCount)
        let needed = target - randomItems.count
        guard needed > 0 else { return }
        // Batch rolling refills (at least 5 missing or running low) with 750ms debounce so rapid 1/s screening
        // doesn't spam /random & trigger 123Pan rate limits!
        if needed < 5 && randomItems.count > 15 { return }
        refillTask?.cancel()
        refillTask = Task {
            try? await Task.sleep(nanoseconds: 750_000_000)
            if Task.isCancelled { return }
            await performRollingRefill()
        }
    }

    private func performRollingRefill() async {
        guard settings.olRollingRefill, !isRefilling else { return }
        let targetKey = currentRouteBucketKey()
        let target = max(10, settings.randomCount)
        let needed = target - randomItems.count
        guard needed > 0 else { return }
        let existingIds = randomItems.map { $0.id }
        await MainActor.run { isRefilling = true }
        defer { Task { @MainActor in isRefilling = false } }
        do {
            let fresh = try await OpenListAPI.shared.fetchRandom(settings: settings, count: needed, exclude: existingIds)
            if Task.isCancelled || fresh.isEmpty { return }
            await MainActor.run {
                guard targetKey.isEmpty || activeBucketKey.isEmpty || targetKey == activeBucketKey else { return }
                let seen = Set(randomItems.map { $0.id })
                let toAppend = fresh.filter { !seen.contains($0.id) }
                if !toAppend.isEmpty {
                    randomItems.append(contentsOf: toAppend)
                    saveCurrentBucketState()
                    // Never steal VPS connections for far-tail items while user is actively screening in fullscreen Viewer!
                    if !viewerOpen {
                        preloadOpenListItems(toAppend, limit: 8)
                    }
                }
            }
        } catch {
            // Silent background refill failure; user can continue screening seamlessly
        }
    }

    private func restoreTrash(ids: [String]) async {
        do {
            let res = try await OpenListAPI.shared.restoreTrash(settings: settings, ids: ids)
            await MainActor.run {
                let restored = res.items ?? []
                if !restored.isEmpty {
                    let idSet = Set(restored.map { $0.id })
                    randomItems = restored + randomItems.filter { !idSet.contains($0.id) }
                }
                trashItems.removeAll { ids.contains($0.id) }
                selectedTrashIds.subtract(ids)
                trashTotal = res.trash_count ?? trashItems.count
                if viewerOpen && viewerIsTrash {
                    if trashItems.isEmpty { viewerOpen = false }
                    else if viewerIndex >= trashItems.count { viewerIndex = trashItems.count - 1 }
                }
                Haptics.success()
                showToast("已恢复到网盘随机列表最前面")
            }
        } catch {
            await MainActor.run { showToast("恢复失败: \(error.localizedDescription)") }
        }
    }

    private func purgeTrash(ids: [String], all: Bool) async {
        // Optimistically remove from UI & badge immediately so purged items never linger visually
        let removedCount = all ? trashItems.count : ids.count
        await MainActor.run {
            if all {
                trashItems.removeAll()
                selectedTrashIds.removeAll()
                trashSelectMode = false
                trashTotal = 0
            } else {
                trashItems.removeAll { ids.contains($0.id) }
                selectedTrashIds.subtract(ids)
                trashTotal = max(0, trashTotal - removedCount)
            }
            if viewerOpen && viewerIsTrash {
                if trashItems.isEmpty { viewerOpen = false }
                else if viewerIndex >= trashItems.count { viewerIndex = trashItems.count - 1 }
            }
        }
        do {
            let res = try await OpenListAPI.shared.purgeTrash(settings: settings, ids: ids, all: all)
            await MainActor.run {
                if let srvCount = res.trash_count {
                    trashTotal = srvCount
                }
                Haptics.success()
                showToast("已彻底删除 \(res.count ?? removedCount) 张网盘文件")
            }
        } catch {
            await MainActor.run { showToast("彻底删除失败: \(error.localizedDescription)") }
            await loadTrash()
        }
    }

    private func replaceItem(oldId: String, newItem: OpenListItem) {
        if let idx = randomItems.firstIndex(where: { $0.id == oldId }) {
            randomItems[idx] = newItem
        }
        refreshToken += 1
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await MainActor.run {
                if toastMessage == text { withAnimation { toastMessage = nil } }
            }
        }
    }
}

// MARK: - High-Speed OpenList Photo Screening Viewer (Zoom + OCR + Crop + LAN GPU Matting + Instant Delete / Favorite)

private struct OpenListEditorSession: Identifiable {
    let id = UUID()
    let item: OpenListItem
    let image: UIImage
}

private struct OpenListMattingSession: Identifiable {
    let id = UUID()
    let item: OpenListItem
    let preview: UIImage?
}

struct OpenListViewerView: View {
    @Binding var items: [OpenListItem]
    @Binding var currentIndex: Int
    let isTrashMode: Bool
    let trashCount: Int
    let pendingFavorites: Int
    let onClose: () -> Void
    let onOpenTrash: () -> Void
    let onOpenFavorites: () -> Void
    let onRefresh: () -> Void
    let onDelete: (OpenListItem) -> Void
    let onFavorite: (OpenListItem) -> Void
    let onRestore: (OpenListItem) -> Void
    let onPermDelete: (OpenListItem) -> Void
    let onItemReplaced: (String, OpenListItem) -> Void
    let onItemInserted: (Int, OpenListItem) -> Int
    let onDeferItemToEnd: (String) -> Void

    @EnvironmentObject var settings: HubSettings

    @State private var loadedImage: UIImage?
    @State private var ambientImage: UIImage?
    @State private var loadFailed = false
    @State private var corruptReason: String?
    @State private var reloadNonce = 0
    @State private var deferredOnceIds: Set<String> = []
    @State private var consecutiveAutoSkips = 0
    @State private var lastDeferToastAt: Date = .distantPast
    @State private var isLoadingOriginal = false
    @State private var isShowingOriginal = false
    @State private var isBusyAction = false
    @State private var isRotating = false
    @State private var localRawRotateTask: Task<(Data, String)?, Never>?
    @State private var visualRotation: Double = 0
    @State private var toastText: String?
    @State private var showHUD = true

    // Apple VisionKit Live Text OCR
    @State private var recognizedText = ""
    @State private var highlightLiveText = false
    @State private var showOCRTextSheet = false

    @State private var sharePayload: SharePayload?
    @State private var editorSession: OpenListEditorSession?
    @State private var mattingSession: OpenListMattingSession?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var pendingActionTask: Task<Void, Never>?
    @State private var showPermDeleteAlert = false

    private var currentItem: OpenListItem? {
        guard currentIndex >= 0 && currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    var body: some View {
        ZStack {
            // Layer 1: Ambient Blurred Background
            GeometryReader { full in
                ZStack {
                    Color.black
                    if let img = ambientImage ?? loadedImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: full.size.width * 1.24, height: full.size.height * 1.24)
                            .position(x: full.size.width * 0.5, y: full.size.height * 0.5)
                            .blur(radius: 52)
                            .saturation(1.45)
                            .opacity(0.62)
                    }
                    Color.black.opacity(0.24)
                }
                .frame(width: full.size.width, height: full.size.height)
                .clipped()
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Layer 2: Zoomable Canvas + Live Text OCR
            ZStack {
                ZoomablePhotoView(
                    image: loadedImage,
                    assetKey: currentItem?.id ?? "",
                    visualRotation: visualRotation,
                    highlightLiveText: highlightLiveText,
                    onLiveTextAnalyzed: { text in
                        withAnimation(.easeInOut(duration: 0.2)) { recognizedText = text }
                    },
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) { showHUD.toggle() }
                    },
                    onSwipeLeft: {
                        if currentIndex < items.count - 1 {
                            Haptics.light()
                            currentIndex += 1
                        }
                    },
                    onSwipeRight: {
                        if currentIndex > 0 {
                            Haptics.light()
                            currentIndex -= 1
                        }
                    },
                    onSwipeDown: {
                        Haptics.light()
                        onClose()
                    }
                )
                .ignoresSafeArea()

                if let reason = corruptReason, loadedImage == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 40, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.22))
                        Text("坏图提醒 · 非有效图片文件")
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundColor(.white)
                        Text(currentItem?.displayName ?? "")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.84))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                        if let it = currentItem {
                            Button {
                                Haptics.medium()
                                if isTrashMode {
                                    showPermDeleteAlert = true
                                } else {
                                    onDelete(it)
                                }
                            } label: {
                                Label(isTrashMode ? "彻底删除此坏图" : "立即删除此坏图", systemImage: "trash.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 10)
                                    .background(Color(red: 1.0, green: 0.27, blue: 0.23), in: Capsule())
                            }
                            .buttonStyle(LiquidPressButtonStyle())
                            .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 22)
                    .frame(maxWidth: 320)
                    .liquidGlassRounded(22, tint: Color.orange.opacity(0.14))
                } else if loadedImage == nil && !loadFailed {
                    ProgressView().tint(.white).scaleEffect(1.25)
                } else if loadFailed && loadedImage == nil {
                    Button {
                        Haptics.light()
                        reloadNonce += 1
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .semibold))
                            Text("图片加载失败，轻点重试").font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .contentShape(Capsule())
                        .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
            }

            // Layer 3: Floating HUD
            VStack(spacing: 0) {
                if showHUD {
                    topBar
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if let msg = toastText {
                    Text(msg)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if showHUD {
                    bottomDock
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!showHUD)
        .task(id: "\(currentItem?.id ?? "")|\(reloadNonce)|\(settings.olActiveURL)") {
            await loadCurrentPhoto()
        }
        .onChange(of: currentItem?.id) { _ in
            // CRITICAL: Switching / deleting / favoriting a photo IMMEDIATELY aborts any in-flight
            // Crop / Share / Save / Matting / LoadOriginal download -> ZERO ghost popups & ZERO wasted traffic!
            cancelPendingAction()
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: payload.fileURLs)
        }
        .sheet(isPresented: $showOCRTextSheet) {
            NavigationStack {
                ScrollView {
                    Text(recognizedText)
                        .textSelection(.enabled)
                        .font(.system(size: 15))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                .navigationTitle("图中识别文字")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showOCRTextSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("复制全部") {
                            UIPasteboard.general.string = recognizedText
                            Haptics.success()
                            showOCRTextSheet = false
                            showToast("已复制全部文字")
                        }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .fullScreenCover(item: $editorSession) { session in
            PhotoEditorSheet(sourceImage: session.image, assetName: session.item.displayName) { data, saveAsNew, isPNG in
                await saveEditedResult(item: session.item, data: data, saveAsNew: saveAsNew, isPNG: isPNG)
            }
        }
        .fullScreenCover(item: $mattingSession) { session in
            let item = session.item
            PhotoMattingSheet(
                asset: AssetItem(id: item.id, name: item.displayName),
                initialPreview: session.preview,
                isOpenList: true,
                onSavedToImmich: { oldId, newId, filename, replaced in
                    let newName = filename ?? item.displayName
                    let dir = (item.path as NSString).deletingLastPathComponent
                    let newPath = (dir as NSString).appendingPathComponent(newName)
                    let updated = OpenListItem(id: newId, path: newPath, folder: item.folder, name: newName, size: item.size, modified: nil)
                    OpenListAPI.shared.bumpCacheBuster(for: oldId)
                    OpenListAPI.shared.bumpCacheBuster(for: newId)
                    if replaced {
                        onItemReplaced(oldId, updated)
                        reloadNonce += 1
                        showToast("去背 PNG 已替换网盘原图")
                    } else {
                        let newIdx = onItemInserted(currentIndex, updated)
                        currentIndex = newIdx
                        reloadNonce += 1
                        showToast("去背 PNG 已另存到网盘，已进入新图浏览")
                    }
                }
            )
            .environmentObject(settings)
        }
        .onDisappear {
            prefetchTask?.cancel()
            OpenListAPI.shared.viewerPrefetchWindow.cancelAll()
            cancelPendingAction()
        }
        .alert("彻底删除网盘原文件？", isPresented: $showPermDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("彻底删除", role: .destructive) {
                if let item = currentItem { onPermDelete(item) }
            }
        } message: {
            Text("将立刻从网盘删除此文件，无法恢复。")
        }
    }

    // MARK: - Top Bar
    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())

            HStack(spacing: 6) {
                Text("\(min(currentIndex + 1, max(1, items.count))) / \(items.count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .fixedSize()
                Text("·").foregroundColor(.white.opacity(0.32))
                Text(currentItem?.displayName ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isLoadingOriginal {
                    ProgressView().tint(.white).scaleEffect(0.62)
                } else if isShowingOriginal {
                    Text("原图")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.22), in: Capsule())
                        .fixedSize()
                } else if settings.isOpenListVPS {
                    Button {
                        Haptics.light()
                        launchPhotoAction { await loadOriginalOnDemand() }
                    } label: {
                        Text("缩略图")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.24), in: Capsule())
                            .contentShape(Capsule())
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .liquidGlassCapsule()

            if !recognizedText.isEmpty {
                Button {
                    Haptics.light()
                    highlightLiveText.toggle()
                    showToast(highlightLiveText ? "已高亮图中文字，长按即可复制" : "已取消文字高亮")
                } label: {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(highlightLiveText ? Color(red: 1.0, green: 0.84, blue: 0.04) : .white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .liquidGlassCircle(tint: highlightLiveText ? Color.yellow.opacity(0.24) : .clear)
                }
                .buttonStyle(LiquidPressButtonStyle())
            }

            Button {
                launchPhotoAction { await downloadOriginalLocally() }
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(isBusyAction)

            Button {
                launchPhotoAction { await shareOriginal() }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(isBusyAction)

            Menu {
                if !isTrashMode {
                    if settings.isOpenListLAN {
                        Button {
                            Haptics.light()
                            launchPhotoAction { await openMatting() }
                        } label: {
                            Label("AI 智能去背 (电脑 GPU)", systemImage: "wand.and.stars")
                        }
                    }

                    Button {
                        launchPhotoAction { await openEditor() }
                    } label: {
                        Label("裁剪与翻转编辑", systemImage: "crop")
                    }

                    Button {
                        Haptics.light()
                        onOpenTrash()
                    } label: {
                        Label(trashCount > 0 ? "暂存回收站 (\(trashCount))" : "暂存回收站", systemImage: "clock.arrow.circlepath")
                    }

                    Button {
                        Haptics.light()
                        onOpenFavorites()
                    } label: {
                        if settings.isOpenListVPS {
                            Label(pendingFavorites > 0 ? "待局域网下载 (\(pendingFavorites))" : "查看待下载队列", systemImage: "arrow.down.circle")
                        } else {
                            Label(pendingFavorites > 0 ? "收藏队列 (\(pendingFavorites) 待传)" : "查看收藏队列", systemImage: "star.circle")
                        }
                    }

                    Button {
                        Haptics.light()
                        deferredOnceIds.removeAll()
                        consecutiveAutoSkips = 0
                        onRefresh()
                    } label: {
                        Label("换一批随机图", systemImage: "shuffle")
                    }
                }

                Divider()

                Button {
                    launchPhotoAction { await downloadOriginalLocally() }
                } label: {
                    Label("下载到本地 (离线管理)", systemImage: "arrow.down.circle")
                }

                Button {
                    launchPhotoAction { await saveOriginalToPhotos() }
                } label: {
                    Label("保存原图到相册", systemImage: "arrow.down.to.line")
                }

                if !recognizedText.isEmpty {
                    Divider()
                    Button {
                        Haptics.success()
                        UIPasteboard.general.string = recognizedText
                        showToast("已复制图中全部识别文字")
                    } label: {
                        Label("复制全部识别文字", systemImage: "doc.on.doc")
                    }
                    Button {
                        Haptics.light()
                        showOCRTextSheet = true
                    } label: {
                        Label("查看 / 选取识别结果", systemImage: "text.alignleft")
                    }
                }

                if settings.isOpenListVPS && !isShowingOriginal {
                    Divider()
                    Button {
                        launchPhotoAction { await loadOriginalOnDemand() }
                    } label: {
                        Label("手动加载无损原图", systemImage: "photo.badge.arrow.down")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
        }
    }

    // MARK: - Bottom Screening Dock (Optimized for High-Speed Delete & Favorite!)
    @ViewBuilder
    private var bottomDock: some View {
        if isTrashMode {
            HStack(spacing: 4) {
                Button {
                    Haptics.medium()
                    if let it = currentItem { onRestore(it) }
                } label: {
                    Label("恢复此图", systemImage: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                        .padding(.horizontal, 22)
                        .frame(height: 52)
                        .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle())

                GlassDivider()

                Button {
                    Haptics.medium()
                    showPermDeleteAlert = true
                } label: {
                    Label("彻底删除", systemImage: "trash.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                        .padding(.horizontal, 22)
                        .frame(height: 52)
                        .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle())
            }
            .padding(.horizontal, 6)
            .frame(height: 62)
            .liquidGlassCapsule()
        } else {
            HStack(spacing: 4) {
                // Wide 1-Tap Instant Delete -> Virtual Trash (Zero Popup!)
                Button {
                    Haptics.medium()
                    cancelPendingAction()
                    if let it = currentItem { onDelete(it) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 16.5, weight: .semibold))
                        Text("删除")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .frame(minWidth: 96, minHeight: 52)
                    .background(Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.15), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))

                GlassDivider()

                Button {
                    Task { await quickRotate(angle: 270) }
                } label: {
                    Image(systemName: "rotate.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isRotating)

                Button {
                    Task { await quickRotate(angle: 90) }
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isRotating)

                GlassDivider()

                // Wide 1-Tap Instant Favorite -> Upload Immich & Delete Source!
                Button {
                    Haptics.medium()
                    cancelPendingAction()
                    if let it = currentItem { onFavorite(it) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 16.5, weight: .semibold))
                        Text("收藏")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.84, blue: 0.04))
                    .frame(minWidth: 96, minHeight: 52)
                    .background(Color(red: 1.0, green: 0.84, blue: 0.04).opacity(0.16), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))
            }
            .padding(.horizontal, 6)
            .frame(height: 62)
            .liquidGlassCapsule()
        }
    }

    // MARK: - Loading & Persistent Sliding-Window Prefetch (Zero-Stutter + Skip-to-Back)

    private func updateSlidingPrefetchWindow() {
        guard !items.isEmpty else { return }
        // In VPS mode, maintain a deep 24-photo lookahead buffer via streaming /api/openlist/media-batch
        // so even 5-10s mobile network dips are completely invisible during rapid screening!
        let aheadCount = settings.isOpenListLAN ? 10 : 24
        let nextMode = settings.isOpenListLAN ? "original" : "preview"
        let conc = 3
        let upcomingIds: [String] = (1...aheadCount).compactMap { offset in
            let idx = currentIndex + offset
            return idx < items.count ? items[idx].id : nil
        }
        OpenListAPI.shared.viewerPrefetchWindow.update(ids: upcomingIds, mode: nextMode, settings: settings, maxConcurrent: conc)
    }

    private func loadCurrentPhoto() async {
        guard let item = currentItem else { return }
        let fileId = item.id

        // Immediately advance the persistent sliding-window prefetcher WITHOUT cancelling still-upcoming downloads!
        updateSlidingPrefetchWindow()

        // Instant memory-cache check:
        // - In LAN mode, NEVER flash the blurry 512px grid thumb on the main canvas (avoids visual jump & double VisionKit OCR);
        //   only show already-cached original immediately, and use cachedSmall strictly for the soft blurred ambient backdrop.
        // - In VPS mode, keep cachedSmall as instant placeholder before the 1280p preview arrives.
        let cachedOrig = OpenListAPI.shared.cachedOriginalImage(for: fileId)
        let cachedSmall = OpenListAPI.shared.cachedThumbOrPreviewImage(for: fileId)
        let instantHit = settings.isOpenListLAN ? cachedOrig : (cachedOrig ?? cachedSmall)

        await MainActor.run {
            loadedImage = instantHit
            ambientImage = cachedSmall ?? instantHit
            loadFailed = false
            corruptReason = nil
            isShowingOriginal = (cachedOrig != nil)
            isLoadingOriginal = false
            visualRotation = 0
            recognizedText = ""
            highlightLiveText = false
        }

        // Skip-to-back eligibility: if server hasn't cached this photo yet (or transient load error) and other photos remain ahead,
        // skip it to the tail immediately (<2ms HTTP 202) while server warms/retries it in the background!
        let canDefer = !isTrashMode
            && items.count > 1
            && currentIndex < items.count - 1
            && !deferredOnceIds.contains(fileId)
            && consecutiveAutoSkips < 12

        if settings.isOpenListLAN {
            // LAN mode: fetch crisp original DIRECTLY (0 thumb->original flash, 0 double layout/OCR!)
            if cachedOrig == nil {
                await MainActor.run { isLoadingOriginal = true }
                do {
                    let orig = try await OpenListAPI.shared.fetchImage(
                        settings: settings,
                        fileId: fileId,
                        mode: "original",
                        highPriority: true,
                        deferIfMiss: canDefer
                    )
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard currentItem?.id == fileId else { return }
                        consecutiveAutoSkips = 0
                        loadedImage = orig
                        if ambientImage == nil { ambientImage = orig }
                        isShowingOriginal = true
                        isLoadingOriginal = false
                        loadFailed = false
                        corruptReason = nil
                    }
                } catch {
                    if Task.isCancelled { return }
                    if case HubAPIError.warmingDeferred = error {
                        await handleDeferredPhotoInViewer(fileId: fileId, notifyServer: true)
                        return
                    }
                    if case HubAPIError.corruptImage(let reason) = error {
                        await MainActor.run {
                            guard currentItem?.id == fileId else { return }
                            consecutiveAutoSkips = 0
                            isLoadingOriginal = false
                            loadedImage = nil
                            ambientImage = nil
                            loadFailed = false
                            corruptReason = reason
                        }
                        return
                    }
                    if case HubAPIError.httpError(let code, _) = error, code == 404 {
                        await handleMissingPhotoInViewer(fileId: fileId)
                        return
                    }
                    if canDefer {
                        await handleDeferredPhotoInViewer(fileId: fileId, notifyServer: true)
                        return
                    }
                    // Graceful fallback to preview if original failed transiently (when no other photos remain to defer ahead)
                    do {
                        let prev = try await OpenListAPI.shared.fetchImage(settings: settings, fileId: fileId, mode: "preview", highPriority: true)
                        if !Task.isCancelled {
                            await MainActor.run {
                                guard currentItem?.id == fileId else { return }
                                consecutiveAutoSkips = 0
                                loadedImage = prev
                                if ambientImage == nil { ambientImage = prev }
                                isShowingOriginal = false
                                isLoadingOriginal = false
                                loadFailed = false
                                corruptReason = nil
                            }
                        }
                    } catch {
                        if !Task.isCancelled {
                            await MainActor.run {
                                guard currentItem?.id == fileId else { return }
                                isLoadingOriginal = false
                                if case HubAPIError.corruptImage(let reason) = error {
                                    loadedImage = nil
                                    ambientImage = nil
                                    loadFailed = false
                                    corruptReason = reason
                                } else if loadedImage == nil {
                                    loadFailed = true
                                }
                            }
                        }
                    }
                }
            } else {
                await MainActor.run { consecutiveAutoSkips = 0 }
            }
        } else {
            // VPS mode: fast crisp 1280p preview (~80-120KB, 0ms instant from sliding-window prefetch!)
            do {
                let prev = try await OpenListAPI.shared.fetchImage(
                    settings: settings,
                    fileId: fileId,
                    mode: "preview",
                    highPriority: true,
                    deferIfMiss: canDefer
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    guard currentItem?.id == fileId else { return }
                    consecutiveAutoSkips = 0
                    loadedImage = prev
                    ambientImage = prev
                    loadFailed = false
                    corruptReason = nil
                }
            } catch {
                if Task.isCancelled { return }
                if case HubAPIError.warmingDeferred = error {
                    await handleDeferredPhotoInViewer(fileId: fileId, notifyServer: true)
                    return
                }
                if case HubAPIError.corruptImage(let reason) = error {
                    await MainActor.run {
                        guard currentItem?.id == fileId else { return }
                        consecutiveAutoSkips = 0
                        loadedImage = nil
                        ambientImage = nil
                        loadFailed = false
                        corruptReason = reason
                    }
                    return
                }
                if case HubAPIError.httpError(let code, _) = error, code == 404 {
                    await handleMissingPhotoInViewer(fileId: fileId)
                    return
                }
                // Transient VPS/upstream error (500/502/timeout) while ready photos exist ahead -> auto-defer to tail!
                if canDefer {
                    await handleDeferredPhotoInViewer(fileId: fileId, notifyServer: true)
                    return
                }
                await MainActor.run {
                    guard currentItem?.id == fileId else { return }
                    if loadedImage == nil { loadFailed = true }
                }
            }
        }
    }

    private func handleDeferredPhotoInViewer(fileId: String, notifyServer: Bool = false) async {
        if notifyServer {
            let s = settings
            Task.detached(priority: .utility) {
                await OpenListAPI.shared.deferItem(settings: s, id: fileId)
            }
        }
        await MainActor.run {
            isLoadingOriginal = false
            deferredOnceIds.insert(fileId)
            consecutiveAutoSkips += 1
            onDeferItemToEnd(fileId)
            let now = Date()
            if now.timeIntervalSince(lastDeferToastAt) > 20 {
                lastDeferToastAt = now
                showToast("未就绪图片已自动排后，优先展示已缓存图片")
            }
        }
    }

    private func handleMissingPhotoInViewer(fileId: String) async {
        await MainActor.run {
            isLoadingOriginal = false
            items.removeAll { $0.id == fileId }
            if items.isEmpty {
                onClose()
            } else {
                if currentIndex >= items.count { currentIndex = items.count - 1 }
                showToast("该图片已在另一端删除，已自动跳过")
            }
        }
    }

    private func cancelPendingAction() {
        pendingActionTask?.cancel()
        pendingActionTask = nil
        localRawRotateTask = nil
        isBusyAction = false
        isRotating = false
    }

    private func launchPhotoAction(_ work: @escaping () async -> Void) {
        pendingActionTask?.cancel()
        pendingActionTask = Task {
            await work()
        }
    }

    private func isCancelledError(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        return false
    }

    private func loadOriginalOnDemand() async {
        guard let item = currentItem, !isLoadingOriginal else { return }
        let targetId = item.id
        await MainActor.run { isLoadingOriginal = true }
        do {
            let orig = try await OpenListAPI.shared.fetchImage(settings: settings, fileId: targetId, mode: "original", highPriority: true)
            if Task.isCancelled { return }
            await MainActor.run {
                guard currentItem?.id == targetId else { return }
                loadedImage = orig
                isShowingOriginal = true
                isLoadingOriginal = false
                Haptics.success()
                showToast("已加载无损原图")
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isLoadingOriginal = false }
                return
            }
            if case HubAPIError.httpError(let code, _) = error, code == 404 {
                await handleMissingPhotoInViewer(fileId: targetId)
                return
            }
            await MainActor.run {
                guard currentItem?.id == targetId else { return }
                isLoadingOriginal = false
                showToast("原图加载失败: \(error.localizedDescription)")
            }
        }
    }

    private func quickRotate(angle: Int) async {
        guard let item = currentItem, !isRotating else { return }
        let targetId = item.id
        let deg: CGFloat = (angle == 90) ? 90 : -90
        let curDisplay = loadedImage
        // Grab already-cached lossless original bytes BEFORE cache buster changes!
        let prevRawTask = localRawRotateTask
        let preCachedRaw = OpenListAPI.shared.cachedOriginalData(for: targetId)

        Haptics.light()
        await MainActor.run { isRotating = true }

        // 1. Rotate display image off-thread (~25ms) so UI updates smoothly without blocking main thread
        var localRotated: UIImage?
        if let curImg = curDisplay {
            let rotated = await Task.detached(priority: .userInitiated) {
                curImg.rotatedByDegrees(deg)
            }.value
            localRotated = rotated
            await MainActor.run {
                guard currentItem?.id == targetId else { return }
                loadedImage = rotated
                ambientImage = rotated
                visualRotation = 0
            }
        } else {
            await MainActor.run {
                guard currentItem?.id == targetId else { return }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    visualRotation += (angle == 90 ? 90 : -90)
                }
            }
        }

        // 2. Rotate full-res lossless raw bytes locally off-thread in parallel with server /rotate!
        // Seeding rotated rawData into rawOrigCache makes immediate Share / Save / Crop 0ms instant (ZERO re-download)!
        let rawTask = Task<(Data, String)?, Never> {
            let baseRaw: (Data, String)?
            if let prev = prevRawTask, let awaited = await prev.value {
                baseRaw = awaited
            } else {
                baseRaw = preCachedRaw
            }
            guard let (rawData, mime) = baseRaw else { return nil }
            let rotatedPair = await OpenListAPI.rotateRawBytesOffThread(data: rawData, mime: mime, degrees: deg)
            if let (outData, outMime) = rotatedPair, let rotDisp = localRotated {
                OpenListAPI.shared.seedImageCache(for: targetId, image: rotDisp, rawData: outData, mime: outMime)
            }
            return rotatedPair
        }
        await MainActor.run {
            if currentItem?.id == targetId {
                localRawRotateTask = rawTask
            }
        }

        // 3. Notify server in background to stage & sync rotated file to 123Pan
        do {
            let res = try await OpenListAPI.shared.rotate(settings: settings, id: targetId, angle: angle)
            let rotatedRaw = await rawTask.value
            await MainActor.run {
                // Re-seed AFTER OpenListAPI.rotate() bumped cacheBuster so rawOrigCache stays 100% hot for Share / Crop / Save!
                if let rotImg = localRotated, let nid = res.new_id {
                    OpenListAPI.shared.seedImageCache(for: nid, image: rotImg, rawData: rotatedRaw?.0, mime: rotatedRaw?.1 ?? "image/jpeg")
                }
                if let updated = res.item {
                    onItemReplaced(targetId, updated)
                }
                if currentItem?.id == targetId || currentItem?.id == res.new_id {
                    visualRotation = 0
                }
                isRotating = false
                Haptics.success()
                showToast("已即时旋转（后台静默同步网盘）")
            }
        } catch {
            await MainActor.run {
                if currentItem?.id == targetId {
                    visualRotation = 0
                    reloadNonce += 1
                }
                isRotating = false
                showToast("旋转失败: \(error.localizedDescription)")
            }
        }
    }

    private func openMatting() async {
        guard let item = currentItem else { return }
        let targetId = item.id
        let previewSnap = loadedImage
        // Let iOS Menu dismissal finish cleanly before presenting fullScreenCover (prevents black-screen transition deadlock!)
        try? await Task.sleep(nanoseconds: 160_000_000)
        if Task.isCancelled { return }
        await MainActor.run {
            guard currentItem?.id == targetId else { return }
            mattingSession = OpenListMattingSession(item: item, preview: previewSnap)
        }
    }

    private func openEditor() async {
        guard let item = currentItem else { return }
        let targetId = item.id
        let fallbackSnapshot = loadedImage
        let alreadyCached = OpenListAPI.shared.hasCachedOriginalData(for: targetId) || (isShowingOriginal && fallbackSnapshot != nil)
        await MainActor.run {
            isBusyAction = true
            if !alreadyCached {
                showToast("正在加载原图进入裁剪…")
            }
        }
        // Let iOS Menu dismissal finish cleanly so fullScreenCover NEVER collides with UIContextMenu dismissal!
        try? await Task.sleep(nanoseconds: 160_000_000)
        if Task.isCancelled {
            await MainActor.run { isBusyAction = false }
            return
        }

        do {
            // If a local lossless rotate just ran (<100ms), wait briefly for its RAM bytes so Crop uses them with 0 network!
            if let rotTask = localRawRotateTask {
                _ = await rotTask.value
            }
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            // Reuses cached raw original bytes on LAN (0 network, <40ms off-thread decode!).
            // Automatically cancelled if user swipes / deletes / favorites away -> ZERO wasted traffic!
            let orig = try await OpenListAPI.shared.fetchRawOriginalImage(settings: settings, fileId: targetId)
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                guard currentItem?.id == targetId else { return }
                editorSession = OpenListEditorSession(item: item, image: orig)
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            if case HubAPIError.httpError(let code, _) = error, code == 404 {
                await MainActor.run { isBusyAction = false }
                await handleMissingPhotoInViewer(fileId: targetId)
                return
            }
            await MainActor.run {
                isBusyAction = false
                // STRICT GUARD: only open fallback if user is STILL viewing this exact same photo!
                guard currentItem?.id == targetId else { return }
                if let fallback = fallbackSnapshot {
                    editorSession = OpenListEditorSession(item: item, image: fallback)
                } else {
                    showToast("加载原图失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func saveEditedResult(item: OpenListItem, data: Data, saveAsNew: Bool, isPNG: Bool) async {
        let stem = (item.displayName as NSString).deletingPathExtension
        let filename = "\(stem.isEmpty ? item.id : stem).\(isPNG ? "png" : "jpg")"
        let mime = isPNG ? "image/png" : "image/jpeg"
        let localEditedImg = UIImage(data: data)

        // Instant zero-wait optimistic display: seed local cache & raw original bytes immediately!
        if !saveAsNew, let img = localEditedImg {
            await MainActor.run {
                loadedImage = img
                ambientImage = img
                isShowingOriginal = true
                OpenListAPI.shared.seedImageCache(for: item.id, image: img, rawData: data, mime: mime)
            }
        }

        do {
            let res = try await OpenListAPI.shared.uploadEdited(
                settings: settings,
                id: item.id,
                imageData: data,
                filename: filename,
                isPNG: isPNG,
                saveAsNew: saveAsNew
            )
            await MainActor.run {
                Haptics.success()
                if let updated = res.item {
                    if let img = localEditedImg {
                        OpenListAPI.shared.seedImageCache(for: updated.id, image: img, rawData: data, mime: mime)
                    }
                    if saveAsNew {
                        let newIdx = onItemInserted(currentIndex, updated)
                        currentIndex = newIdx
                        if let img = localEditedImg {
                            loadedImage = img
                            ambientImage = img
                            isShowingOriginal = true
                        }
                        showToast("已即时另存新图（后台静默上传网盘）")
                    } else {
                        onItemReplaced(item.id, updated)
                        if let img = localEditedImg {
                            loadedImage = img
                            ambientImage = img
                            isShowingOriginal = true
                        }
                        showToast("裁剪已即时生效（后台静默替换网盘）")
                    }
                } else {
                    reloadNonce += 1
                    showToast("保存成功")
                }
            }
        } catch {
            await MainActor.run {
                reloadNonce += 1
                showToast("保存失败: \(error.localizedDescription)")
            }
        }
    }

    private func downloadOriginalLocally() async {
        guard let item = currentItem else { return }
        let targetId = item.id
        let pendingRot = localRawRotateTask
        let cached = OpenListAPI.shared.hasCachedOriginalData(for: targetId) || (pendingRot != nil)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在下载网盘原图到本地…") }
        }
        do {
            let data: Data
            let mime: String
            if let rotTask = pendingRot, let pair = await rotTask.value {
                (data, mime) = pair
            } else {
                (data, mime) = try await OpenListAPI.shared.fetchOriginalData(settings: settings, fileId: targetId)
            }
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            _ = try await LocalDownloadsManager.shared.saveDownload(
                data: data,
                suggestedName: item.displayName,
                mime: mime,
                source: "网盘"
            )
            await MainActor.run {
                isBusyAction = false
                Haptics.success()
                showToast("已下载到「下载」管理（离线可用）")
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentItem?.id == targetId {
                    showToast("下载失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func saveOriginalToPhotos() async {
        guard let item = currentItem else { return }
        let targetId = item.id
        let pendingRot = localRawRotateTask
        let cached = OpenListAPI.shared.hasCachedOriginalData(for: targetId) || (pendingRot != nil)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在下载无损原图…") }
        }
        do {
            let data: Data
            let mime: String
            if let rotTask = pendingRot, let pair = await rotTask.value {
                (data, mime) = pair
            } else {
                (data, mime) = try await OpenListAPI.shared.fetchOriginalData(settings: settings, fileId: targetId)
            }
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            try await OriginalFileHelper.saveToPhotos(data: data, filename: item.displayName, mime: mime)
            await MainActor.run {
                isBusyAction = false
                Haptics.success()
                showToast("原图已保存到 iPhone 相册")
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentItem?.id == targetId {
                    showToast("保存失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func shareOriginal() async {
        guard let item = currentItem else { return }
        let targetId = item.id
        let pendingRot = localRawRotateTask
        let cached = OpenListAPI.shared.hasCachedOriginalData(for: targetId) || (pendingRot != nil)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在准备原图分享…") }
        }
        do {
            let data: Data
            let mime: String
            if let rotTask = pendingRot, let pair = await rotTask.value {
                (data, mime) = pair
            } else {
                (data, mime) = try await OpenListAPI.shared.fetchOriginalData(settings: settings, fileId: targetId)
            }
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            let url = try OriginalFileHelper.writeTempFile(data: data, suggestedName: item.displayName, mime: mime)
            await MainActor.run {
                isBusyAction = false
                guard currentItem?.id == targetId else { return }
                sharePayload = SharePayload(fileURL: url)
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentItem?.id == targetId {
                    showToast("分享失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await MainActor.run {
                if toastText == text { withAnimation { toastText = nil } }
            }
        }
    }
}

// MARK: - OpenList Folder Multi-Select Sheet

struct OpenListFolderPickerSheet: View {
    let initialSelected: [String]
    let onSave: ([String]) -> Void

    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @State private var currentPath = "/123pan"
    @State private var entries: [OpenListBrowseEntry] = []
    @State private var selected: Set<String> = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        goUp()
                    } label: {
                        Label("上一级", systemImage: "chevron.up")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(currentPath == "/")

                    Text(currentPath)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(white: 0.1))

                if !selected.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(selected).sorted(), id: \.self) { p in
                                Button {
                                    selected.remove(p)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(p).font(.caption).lineLimit(1)
                                        Image(systemName: "xmark.circle.fill").font(.caption2)
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.blue.opacity(0.35), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                    .background(Color(white: 0.08))
                }

                if loading {
                    Spacer()
                    ProgressView("加载网盘目录…")
                    Spacer()
                } else if let err = errorText {
                    Spacer()
                    VStack(spacing: 12) {
                        Text(err).font(.subheadline).foregroundColor(.orange).multilineTextAlignment(.center)
                        Button("返回根目录") { Task { await loadDir("/") } }
                    }
                    .padding()
                    Spacer()
                } else {
                    List {
                        ForEach(entries) { e in
                            let isSel = selected.contains(e.path)
                            HStack(spacing: 12) {
                                Button {
                                    Haptics.light()
                                    if isSel { selected.remove(e.path) }
                                    else { selected.insert(e.path) }
                                } label: {
                                    Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22))
                                        .foregroundColor(isSel ? .blue : .secondary)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Task { await loadDir(e.path) }
                                } label: {
                                    HStack {
                                        Image(systemName: "folder.fill")
                                            .foregroundColor(.blue)
                                        Text(e.name)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("选择图库文件夹 (\(selected.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并扫描") {
                        onSave(Array(selected).sorted())
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            selected = Set(initialSelected)
            await loadDir("/123pan")
        }
    }

    private func goUp() {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        Task { await loadDir(parent.isEmpty ? "/" : parent) }
    }

    private func loadDir(_ path: String) async {
        await MainActor.run { loading = true; errorText = nil; currentPath = path }
        do {
            let resp = try await OpenListAPI.shared.browse(settings: settings, path: path)
            await MainActor.run {
                currentPath = resp.path
                entries = resp.entries ?? []
                loading = false
            }
        } catch {
            await MainActor.run {
                loading = false
                errorText = "读取目录失败: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - OpenList Favorites Upload Queue Sheet

struct OpenListFavoritesSheet: View {
    let onChanged: () -> Void
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var items: [OpenListFavoriteTask] = []
    @State private var pending = 0
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ZStack {
                if loading && (!settings.isOpenListVPS || vpsDownloads.items.isEmpty) {
                    ProgressView("加载收藏队列…")
                } else if settings.isOpenListVPS {
                    List {
                        Section {
                            Text("VPS 模式下点击「收藏」不再直接上传到 Immich，而是自动加入待下载队列；切回局域网模式后会自动下载到「下载」页面并删除网盘原图。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if !vpsDownloads.items.isEmpty {
                            Section("待局域网下载 (\(vpsDownloads.items.count))") {
                                ForEach(vpsDownloads.items) { item in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(item.displayName)
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(1)
                                            Spacer()
                                            Text(item.status.label)
                                                .font(.caption.weight(.bold))
                                                .foregroundColor(vpsStatusColor(item.status))
                                        }
                                        if let err = item.lastError, !err.isEmpty {
                                            Text(err)
                                                .font(.caption2)
                                                .foregroundColor(.orange)
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            vpsDownloads.removeItem(id: item.id)
                                            Task {
                                                _ = try? await OpenListAPI.shared.clearFavorites(settings: settings, id: item.id)
                                                await load()
                                                onChanged()
                                            }
                                        } label: {
                                            Label("移除", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }

                        let historyItems = items.filter { t in !vpsDownloads.items.contains(where: { $0.id == t.id }) }
                        if !historyItems.isEmpty {
                            Section("服务端记录") {
                                ForEach(historyItems) { task in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(task.name)
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(1)
                                            Spacer()
                                            Text(task.statusLabel)
                                                .font(.caption.weight(.bold))
                                                .foregroundColor(statusColor(task.status))
                                        }
                                        if let err = task.last_err, !err.isEmpty {
                                            Text(err)
                                                .font(.caption2)
                                                .foregroundColor(.orange)
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            Task {
                                                _ = try? await OpenListAPI.shared.clearFavorites(settings: settings, id: task.id)
                                                await load()
                                                onChanged()
                                            }
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        } else if vpsDownloads.items.isEmpty {
                            Section {
                                VStack(spacing: 10) {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.system(size: 36, weight: .light))
                                        .foregroundColor(.secondary)
                                    Text("暂无待局域网下载的图片")
                                        .foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                } else if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "star.circle")
                            .font(.system(size: 40, weight: .light))
                            .foregroundColor(.secondary)
                        Text("暂无收藏传输记录")
                            .foregroundColor(.secondary)
                    }
                } else {
                    List {
                        ForEach(items) { task in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(task.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(task.statusLabel)
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(statusColor(task.status))
                                }
                                if let err = task.last_err, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.vertical, 2)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if task.status != "uploading" {
                                    Button(role: .destructive) {
                                        Task {
                                            _ = try? await OpenListAPI.shared.clearFavorites(settings: settings, id: task.id)
                                            await load()
                                            onChanged()
                                        }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(settings.isOpenListVPS
                             ? (vpsDownloads.activeCount > 0 ? "待局域网下载 (\(vpsDownloads.activeCount))" : "VPS 收藏下载队列")
                             : (pending > 0 ? "收藏队列 (\(pending) 待传)" : "收藏传输记录"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    if items.contains(where: { $0.status == "done" || $0.status == "done_readonly" || $0.status == "done_downloaded" || $0.status == "failed" }) {
                        Button("清空记录") {
                            Task {
                                _ = try? await OpenListAPI.shared.clearFavorites(settings: settings)
                                await load()
                                onChanged()
                            }
                        }
                    }
                    if !settings.isOpenListVPS {
                        Button("立即重试") {
                            Task {
                                try? await OpenListAPI.shared.retryFavorites(settings: settings)
                                try? await Task.sleep(nanoseconds: 500_000_000)
                                await load()
                                onChanged()
                            }
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func vpsStatusColor(_ status: PendingVPSDownloadStatus) -> Color {
        switch status {
        case .queued: return .cyan
        case .downloading: return .blue
        case .pendingDelete: return .green
        case .retryWait: return .orange
        case .failed: return .red
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "done", "done_readonly", "done_downloaded": return .green
        case "failed": return .red
        case "pending_download": return .cyan
        case "waiting_pc", "retry_wait": return .orange
        default: return .blue
        }
    }

    private func load() async {
        await MainActor.run { loading = true }
        if let resp = try? await OpenListAPI.shared.fetchFavorites(settings: settings) {
            await MainActor.run {
                items = resp.items ?? []
                pending = resp.pending ?? 0
                if settings.isOpenListVPS {
                    vpsDownloads.mergeFromVPSTasks(items)
                }
                loading = false
            }
        } else {
            await MainActor.run { loading = false }
        }
    }
}
