import SwiftUI

enum MainTab: String {
    case random
    case trash
}

struct ContentView: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var downloads = LocalDownloadsManager.shared
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("appSpace") private var appSpaceRaw: String = AppSpace.immich.rawValue
    @State private var activeTab: MainTab = .random
    @State private var hasMountedOpenList = false
    @State private var hasLoadedImmichOnce = false

    private var appSpace: AppSpace {
        get { AppSpace(rawValue: appSpaceRaw) ?? .immich }
    }
    @State private var randomAssets: [AssetItem] = []
    @State private var isLoadingRandom = false

    @State private var trashAssets: [AssetItem] = []
    @State private var trashTotal = 0
    @State private var trashPage = 1
    @State private var trashHasMore = false
    @State private var isLoadingTrash = false
    @State private var trashSelectMode = false
    @State private var selectedTrashIds: Set<String> = []

    @State private var refreshToken = 0
    @State private var errorMessage: String?
    @State private var toastMessage: String?

    @State private var viewerOpen = false
    @State private var viewerIsTrash = false
    @State private var viewerIndex = 0

    @State private var showSettings = false
    @State private var showClassifySheet = false
    @State private var classifyResp: ClassifyStatusResponse?
    @State private var lastFilterUpdatedAt: Int64 = 0
    @AppStorage("immichStreamMode") private var immichStreamMode = false
    @AppStorage("immichLastCursorId") private var immichLastCursorId = ""
    @State private var immichCursorSyncTask: Task<Void, Never>?
    @State private var pendingScrollTargetId: String?
    @State private var isAppendingStream = false
    @State private var streamRecentIds: [String] = []
    @State private var lastGridStreamShiftAt: Date = .distantPast
    @State private var showEmptyTrashAlert = false
    @State private var showDeleteSelectedAlert = false

    private var gridColumns: [GridItem] {
        let count = max(2, min(4, settings.gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    var body: some View {
        ZStack {
            // Deep OLED canvas with subtle ambient top sheen
            LinearGradient(
                colors: [Color(white: 0.05), .black, .black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Keep all 3 spaces mounted in a ZStack so switching Immich / 网盘 / 下载 NEVER destroys state or re-fetches!
            // Immich Space
            ZStack {
                // Keep Random & Trash grids mounted too so switching tabs preserves scroll position & images
                ZStack {
                    randomGridView
                        .opacity(activeTab == .random ? 1 : 0)
                        .allowsHitTesting(activeTab == .random)
                    trashGridView
                        .opacity(activeTab == .trash ? 1 : 0)
                        .allowsHitTesting(activeTab == .trash)
                }

                // Progressive Top Status-Bar Blur Shield (iOS 27 Glass Depth)
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.76), location: 0.0),
                            .init(color: .black.opacity(0.32), location: 0.55),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 118)
                    .allowsHitTesting(false)
                    Spacer()
                }
                .ignoresSafeArea(edges: .top)

                // Floating iOS 27 Liquid Glass Chrome (Immich)
                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 12)
                        .padding(.top, 6)

                    if activeTab == .random && settings.mode == .hubServer {
                        categoryFilterBar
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
                            .padding(.bottom, activeTab == .trash && trashSelectMode ? 10 : 76)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if activeTab == .trash && (trashSelectMode || !selectedTrashIds.isEmpty) {
                        trashActionDock
                            .padding(.bottom, 74)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .opacity(appSpace == .immich ? 1 : 0)
            .allowsHitTesting(appSpace == .immich)
            .zIndex(appSpace == .immich ? 1 : 0)

            // OpenList Cloud Screening Space (lazily mounted on first visit, then kept alive until app exits!)
            if hasMountedOpenList || appSpace == .openlist {
                OpenListSpaceView(onOpenSettings: { showSettings = true })
                    .environmentObject(settings)
                    .opacity(appSpace == .openlist ? 1 : 0)
                    .allowsHitTesting(appSpace == .openlist)
                    .zIndex(appSpace == .openlist ? 1 : 0)
            }

            // Offline Downloads Space (always mounted, zero network cost)
            DownloadsSpaceView(onOpenSettings: { showSettings = true })
                .environmentObject(settings)
                .opacity(appSpace == .downloads ? 1 : 0)
                .allowsHitTesting(appSpace == .downloads)
                .zIndex(appSpace == .downloads ? 1 : 0)

            // Floating Bottom Liquid Glass Space Switcher (Immich | 网盘 | 下载)
            VStack {
                Spacer()
                HStack(spacing: 3) {
                    spacePillButton(title: "Immich", icon: "photo.on.rectangle.angled", space: .immich)
                    spacePillButton(title: "网盘", icon: "icloud", space: .openlist)
                    spacePillButton(title: "下载", icon: vpsDownloads.isDownloading ? "arrow.down.circle.fill" : "arrow.down.circle", space: .downloads, badge: downloads.items.count)
                }
                .padding(4)
                .liquidGlassCapsule()
                .padding(.bottom, 10)
            }
            .zIndex(10)
        }
        .preferredColorScheme(.dark)
        .task {
            if appSpace == .openlist {
                hasMountedOpenList = true
            }
            NetworkRouteManager.shared.startMonitoring(settings: settings) {
                // Route switch (LAN <-> External or PC reconnect after reboot):
                // Always re-sync stream mode, classification filter & progress, and restore feed if empty!
                Task {
                    await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                    await syncImmichStreamMode()
                    if randomAssets.isEmpty && appSpace == .immich {
                        await loadRandom(forceRefresh: false)
                    }
                    await refreshTrashCount()
                }
            }
            async let r1: Void = NetworkRouteManager.shared.resolveBestRoute(settings: settings)
            async let r2: Void = NetworkRouteManager.shared.resolveOpenListRoute(settings: settings)
            _ = await (r1, r2)
            VPSFavoriteDownloadManager.shared.triggerIfLANReady(settings: settings, forceResetBackoff: true)
            if appSpace == .immich && !hasLoadedImmichOnce {
                hasLoadedImmichOnce = true
                await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                await syncImmichStreamMode()
                await loadRandom(forceRefresh: false)
            } else {
                await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                await syncImmichStreamMode()
            }
            await refreshTrashCount()
        }
        .onChange(of: appSpaceRaw) { _ in
            if appSpace == .openlist {
                hasMountedOpenList = true
            } else if appSpace == .immich {
                Task {
                    await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                    await syncImmichStreamMode()
                    if randomAssets.isEmpty {
                        hasLoadedImmichOnce = true
                        await loadRandom(forceRefresh: false)
                    }
                    await refreshTrashCount()
                }
            }
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                // Returning from background NEVER wipes the current batch — only silently checks route & loads if empty!
                Task {
                    async let r1: Void = NetworkRouteManager.shared.resolveBestRoute(settings: settings)
                    async let r2: Void = NetworkRouteManager.shared.resolveOpenListRoute(settings: settings)
                    _ = await (r1, r2)
                    VPSFavoriteDownloadManager.shared.triggerIfLANReady(settings: settings, forceResetBackoff: true)
                    LocalDownloadsManager.shared.purgeExpiredTrash()
                    if appSpace == .immich && randomAssets.isEmpty {
                        await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                        await syncImmichStreamMode()
                        await loadRandom(forceRefresh: false)
                    } else if appSpace == .immich {
                        await refreshClassifyStatus(autoReloadOnRemoteChange: true)
                        await syncImmichStreamMode()
                    }
                    await refreshTrashCount()
                }
            }
        }
        .onChange(of: settings.olActiveRoute) { newRoute in
            if newRoute == .lan {
                VPSFavoriteDownloadManager.shared.triggerIfLANReady(settings: settings, forceResetBackoff: true)
            }
        }
        .onChange(of: viewerIndex) { newIdx in
            guard viewerOpen, !viewerIsTrash, newIdx >= 0, newIdx < randomAssets.count else { return }
            recordImmichCursor(randomAssets[newIdx].id)
        }
        .fullScreenCover(isPresented: $viewerOpen) {
            PhotoViewerView(
                items: viewerIsTrash ? $trashAssets : $randomAssets,
                currentIndex: $viewerIndex,
                isTrashMode: viewerIsTrash,
                trashCount: trashTotal,
                onClose: { viewerOpen = false },
                onOpenTrash: {
                    viewerOpen = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        activeTab = .trash
                    }
                    Task { await loadTrash(reset: true) }
                },
                onRefresh: { Task { await loadRandom(forceRefresh: true) } },
                onDelete: { item in deleteRandomAsset(item) },
                onRestore: { item in Task { await restoreTrash(ids: [item.id]) } },
                onPermDelete: { item in Task { await permanentlyDeleteTrash(ids: [item.id]) } },
                onAssetReplaced: { oldId, newId in
                    replaceAssetId(oldId: oldId, newId: newId)
                },
                onNeedMore: {
                    Task { await appendMoreImmichRandom(fromViewer: true) }
                }
            )
            .environmentObject(settings)
        }
        .sheet(isPresented: $showClassifySheet) {
            ClassifyFilterPickerSheet(statusResp: $classifyResp) { updatedFilter, _ in
                lastFilterUpdatedAt = updatedFilter.updated_at
                Task { await loadRandom(forceRefresh: true) }
            }
            .environmentObject(settings)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(onSaved: {
                Task {
                    if randomAssets.isEmpty && appSpace == .immich {
                        await loadRandom()
                    }
                    await refreshTrashCount()
                }
            })
            .environmentObject(settings)
        }
        .alert("清空 Immich 回收站？", isPresented: $showEmptyTrashAlert) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                Task { await emptyTrash() }
            }
        } message: {
            Text("此操作会永久删除 Immich 回收站中的所有项目，无法撤销。")
        }
        .alert("永久删除所选图片？", isPresented: $showDeleteSelectedAlert) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                let ids = Array(selectedTrashIds)
                Task { await permanentlyDeleteTrash(ids: ids) }
            }
        } message: {
            Text("将永久删除选中的 \(selectedTrashIds.count) 张图片，无法恢复。")
        }
    }

    // MARK: - iOS 27 Floating Liquid Glass Top Bar
    private var topBar: some View {
        HStack(spacing: 8) {
            // Left: Segmented Optical Glass Pill
            HStack(spacing: 2) {
                tabPillButton(title: "随机", count: randomAssets.count, tab: .random)
                tabPillButton(title: "回收站", count: trashTotal, tab: .trash)
            }
            .padding(4)
            .liquidGlassCapsule()

            Spacer(minLength: 4)

            // Right: Action Lenses
            if activeTab == .random {
                Button {
                    Haptics.light()
                    Task { await loadRandom(forceRefresh: true) }
                } label: {
                    HStack(spacing: 5) {
                        if isLoadingRandom {
                            ProgressView().tint(.white).scaleEffect(0.78)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        Text("刷新")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 42)
                    .liquidGlassCapsule()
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
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 13)
                        .frame(height: 42)
                        .liquidGlassCapsule()
                }
                .buttonStyle(LiquidPressButtonStyle())

                Button {
                    Haptics.medium()
                    showEmptyTrashAlert = true
                } label: {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                        .frame(width: 42, height: 42)
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
            }

            Button {
                Haptics.light()
                showSettings = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(routeBadgeColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: routeBadgeColor.opacity(0.8), radius: 4)
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 12)
                .frame(height: 42)
                .liquidGlassCapsule()
            }
            .buttonStyle(LiquidPressButtonStyle())
        }
    }

    private var routeBadgeColor: Color {
        switch settings.activeRoute {
        case .lan: return Color(red: 0.19, green: 0.82, blue: 0.35)
        case .external: return Color(red: 0.04, green: 0.52, blue: 1.0)
        case .discovering: return .orange
        case .offline: return Color(red: 1.0, green: 0.27, blue: 0.23)
        }
    }

    private func spacePillButton(title: String, icon: String, space: AppSpace, badge: Int = 0) -> some View {
        let isActive = appSpace == space
        return Button {
            Haptics.light()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                appSpaceRaw = space.rawValue
            }
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.white.opacity(isActive ? 0.26 : 0.14), in: Capsule())
                }
            }
            .foregroundColor(isActive ? .white : .white.opacity(0.62))
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background(
                isActive ? AnyShapeStyle(.white.opacity(0.22)) : AnyShapeStyle(.clear),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LiquidPressButtonStyle(scale: 0.95))
    }

    private func tabPillButton(title: String, count: Int, tab: MainTab) -> some View {
        Button {
            Haptics.light()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                activeTab = tab
            }
            if tab == .trash {
                Task { await loadTrash(reset: true) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(.white.opacity(activeTab == tab ? 0.24 : 0.10), in: Capsule())
            }
            .foregroundColor(activeTab == tab ? .white : .white.opacity(0.62))
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(
                activeTab == tab
                    ? AnyShapeStyle(.white.opacity(0.22))
                    : AnyShapeStyle(.clear),
                in: Capsule()
            )
        }
        .buttonStyle(LiquidPressButtonStyle(scale: 0.95))
    }

    // MARK: - Compact Synced Category Filter Bar (Pinned Active Selections + Half-Sheet Picker)
    private var categoryFilterBar: some View {
        let filter = classifyResp?.filter ?? .empty
        let allCats = classifyResp?.categories ?? []
        let catMap = Dictionary(uniqueKeysWithValues: allCats.map { ($0.id, $0) })
        let activeCount = filter.include.count + filter.exclude.count
        let isRunning = classifyResp?.status.running ?? false
        let totalCount = classifyResp?.status.total_assets ?? 0

        // When no filter is active, show only top 5 high-frequency quick pills (style/rating prioritized) so bar stays sleek!
        let quickPills: [ClassifyCategoryItem] = {
            let enabled = allCats.filter { $0.enabled && $0.count > 0 }
            let core = enabled.filter { $0.group == "style" || $0.group == "rating" }
            let rest = enabled.filter { $0.group != "style" && $0.group != "rating" }
            return Array((core + rest).prefix(5))
        }()

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Primary Entry: Opens Half-Sheet Grouped Filter Picker
                Button {
                    Haptics.light()
                    showClassifySheet = true
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: isRunning && !filter.isActive ? "sparkles" : "line.3.horizontal.decrease.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                        if filter.isActive {
                            Text("筛选 (\(activeCount))")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        } else if isRunning {
                            Text("筛选 · 识别中")
                                .font(.system(size: 12, weight: .semibold))
                        } else {
                            Text("筛选分类")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .bold))
                            .opacity(0.75)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 31)
                    .liquidGlassCapsule(tint: filter.isActive ? Color.blue.opacity(0.55) : (isRunning ? Color.blue.opacity(0.32) : .clear))
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.94))

                // Synced Immich Infinite Stream Mode Toggle
                Button {
                    Haptics.light()
                    toggleImmichStreamMode()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "infinity")
                            .font(.system(size: 11.5, weight: .bold))
                        Text(immichStreamMode ? "流式开" : "流式")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 31)
                    .liquidGlassCapsule(tint: immichStreamMode ? Color.green.opacity(0.55) : .clear)
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.94))

                if filter.isActive {
                    // Pinned Active Include Chips (Tap to Remove Immediately!)
                    ForEach(filter.include, id: \.self) { cid in
                        Button {
                            Haptics.light()
                            toggleCategory(cid, exclude: false)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text(catMap[cid]?.name ?? cid)
                                    .font(.system(size: 12, weight: .semibold))
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .opacity(0.8)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .frame(height: 31)
                            .liquidGlassCapsule(tint: Color.blue.opacity(0.62))
                        }
                        .buttonStyle(LiquidPressButtonStyle(scale: 0.94))
                    }

                    // Pinned Active Exclude Chips (Tap to Remove Immediately!)
                    ForEach(filter.exclude, id: \.self) { cid in
                        Button {
                            Haptics.light()
                            toggleCategory(cid, exclude: true)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "minus.circle.fill")
                                    .font(.system(size: 10.5))
                                Text(catMap[cid]?.name ?? cid)
                                    .font(.system(size: 12, weight: .semibold))
                                    .strikethrough()
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .opacity(0.8)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .frame(height: 31)
                            .liquidGlassCapsule(tint: Color.red.opacity(0.56))
                        }
                        .buttonStyle(LiquidPressButtonStyle(scale: 0.94))
                    }

                    // 1-Tap Clear All
                    Button {
                        Haptics.light()
                        applySyncedCategoryFilter(include: [], exclude: [])
                    } label: {
                        Text("清空")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 10)
                            .frame(height: 31)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidPressButtonStyle(scale: 0.94))
                } else {
                    // Idle state: "全部" + top 5 quick shortcuts
                    Button {
                        Haptics.light()
                        applySyncedCategoryFilter(include: [], exclude: [])
                    } label: {
                        HStack(spacing: 4) {
                            Text("全部")
                                .font(.system(size: 12, weight: .semibold))
                            if totalCount > 0 {
                                Text("\(totalCount)")
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .opacity(0.75)
                            }
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 31)
                        .liquidGlassCapsule(tint: Color.blue.opacity(0.52))
                    }
                    .buttonStyle(LiquidPressButtonStyle(scale: 0.94))

                    ForEach(quickPills) { cat in
                        let tint: Color = cat.id == "rating:nsfw"
                            ? Color.red.opacity(0.20)
                            : (cat.id == "rating:suggestive" ? Color.orange.opacity(0.16) : .clear)
                        HStack(spacing: 4) {
                            Text(cat.name)
                                .font(.system(size: 12, weight: .semibold))
                            Text("\(cat.count)")
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .opacity(0.75)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 31)
                        .liquidGlassCapsule(tint: tint)
                        .contentShape(Capsule())
                        .onTapGesture {
                            Haptics.light()
                            toggleCategory(cat.id, exclude: false)
                        }
                        .onLongPressGesture(minimumDuration: 0.38) {
                            Haptics.medium()
                            toggleCategory(cat.id, exclude: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func toggleCategory(_ catId: String, exclude: Bool) {
        let cur = classifyResp?.filter ?? .empty
        var inc = Set(cur.include)
        var exc = Set(cur.exclude)
        if exclude {
            inc.remove(catId)
            if exc.contains(catId) { exc.remove(catId) } else { exc.insert(catId) }
        } else {
            exc.remove(catId)
            if inc.contains(catId) { inc.remove(catId) } else { inc.insert(catId) }
        }
        applySyncedCategoryFilter(include: Array(inc), exclude: Array(exc))
    }

    private func applySyncedCategoryFilter(include: [String], exclude: [String]) {
        let mode = classifyResp?.filter.match_mode ?? "smart"
        Task {
            do {
                let res = try await HubAPI.shared.updateClassifyFilter(
                    settings: settings,
                    include: include,
                    exclude: exclude,
                    matchMode: mode
                )
                await MainActor.run {
                    if var resp = classifyResp {
                        resp.filter = res.filter
                        resp.match_count = res.match_count
                        classifyResp = resp
                    }
                    lastFilterUpdatedAt = res.filter.updated_at
                }
                await loadRandom(forceRefresh: true)
            } catch {
                await MainActor.run {
                    showToast("切换分类失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func refreshClassifyStatus(autoReloadOnRemoteChange: Bool) async {
        guard settings.mode == .hubServer else { return }
        guard let fresh = try? await HubAPI.shared.fetchClassifyStatus(settings: settings) else { return }
        let remoteChanged = autoReloadOnRemoteChange && lastFilterUpdatedAt > 0 && fresh.filter.updated_at > lastFilterUpdatedAt
        await MainActor.run {
            classifyResp = fresh
            lastFilterUpdatedAt = fresh.filter.updated_at
        }
        if remoteChanged {
            await loadRandom()
        }
    }

    // MARK: - Overlap-Free Uniform Squircle Photo Grid (Random)
    private var randomGridView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let err = errorMessage, randomAssets.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 40, weight: .light))
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                        HStack(spacing: 12) {
                            Button("自动搜索") {
                                Task {
                                    await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
                                    await refreshClassifyStatus(autoReloadOnRemoteChange: false)
                                    await syncImmichStreamMode()
                                    await loadRandom(forceRefresh: false)
                                    await refreshTrashCount()
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule(tint: .blue.opacity(0.35))
                            .buttonStyle(LiquidPressButtonStyle())

                            Button("服务器设置") { showSettings = true }
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .liquidGlassCapsule()
                                .buttonStyle(LiquidPressButtonStyle())
                        }
                    }
                    .padding(.top, 160)
                    .padding(.horizontal, 28)
                } else if randomAssets.isEmpty && !isLoadingRandom {
                    Text("暂无图片，点击右上角刷新抽取")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.45))
                        .padding(.top, 170)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(Array(randomAssets.enumerated()), id: \.element.id) { idx, item in
                            randomTile(item: item, index: idx)
                                .id(item.id)
                                .onAppear {
                                    if immichStreamMode && idx >= max(0, randomAssets.count - 5) {
                                        Task { await appendMoreImmichRandom(fromViewer: false) }
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, settings.mode == .hubServer ? 102 : 60)
                    .padding(.bottom, 36)
                }
            }
            .onChange(of: pendingScrollTargetId) { target in
                guard let id = target, !id.isEmpty else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    proxy.scrollTo(id, anchor: .center)
                    pendingScrollTargetId = nil
                }
            }
        }
        .refreshable {
            await refreshClassifyStatus(autoReloadOnRemoteChange: false)
            await syncImmichStreamMode()
            await loadRandom(forceRefresh: true)
        }
    }

    /// Strict-bounds tile: Color.clear locks exact cell width/height BEFORE image loads so tiles NEVER overlap or stack!
    private func randomTile(item: AssetItem, index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return Color(white: 0.08)
            .aspectRatio(0.76, contentMode: .fit)
            .overlay {
                AsyncAssetImage(assetId: item.id, kind: "thumb", contentMode: .fill, refreshToken: refreshToken)
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.24), .white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.65
                )
            )
            .contentShape(shape)
            .onTapGesture {
                Haptics.light()
                viewerIsTrash = false
                viewerIndex = index
                recordImmichCursor(item.id)
                viewerOpen = true
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    Haptics.medium()
                    deleteRandomAsset(item)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.84))
                .padding(7)
            }
    }

    // MARK: - Overlap-Free Recently Deleted / Trash Grid
    private var trashGridView: some View {
        ScrollView {
            if trashAssets.isEmpty && !isLoadingTrash {
                VStack(spacing: 12) {
                    Image(systemName: "trash")
                        .font(.system(size: 38, weight: .light))
                        .foregroundColor(.white.opacity(0.35))
                    Text("最近删除为空")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.48))
                }
                .padding(.top, 170)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(Array(trashAssets.enumerated()), id: \.element.id) { idx, item in
                        trashTile(item: item, index: idx)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 60)
                .padding(.bottom, 100)

                if trashHasMore {
                    Button {
                        trashPage += 1
                        Task { await loadTrash(reset: false) }
                    } label: {
                        Text(isLoadingTrash ? "加载中…" : "加载更多")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 11)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                    .padding(.bottom, 96)
                }
            }
        }
        .refreshable {
            await loadTrash(reset: true)
        }
    }

    private func trashTile(item: AssetItem, index: Int) -> some View {
        let isSelected = selectedTrashIds.contains(item.id)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return Color(white: 0.08)
            .aspectRatio(0.76, contentMode: .fit)
            .overlay {
                AsyncAssetImage(assetId: item.id, kind: "thumb", contentMode: .fill, refreshToken: refreshToken)
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    isSelected ? Color(red: 0.04, green: 0.52, blue: 1.0) : .white.opacity(0.18),
                    lineWidth: isSelected ? 3 : 0.65
                )
            )
            .contentShape(shape)
            .scaleEffect(isSelected ? 0.95 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isSelected)
            .onTapGesture {
                Haptics.light()
                if trashSelectMode {
                    toggleTrashSelection(item.id)
                } else {
                    viewerIsTrash = true
                    viewerIndex = index
                    viewerOpen = true
                }
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    Haptics.light()
                    if !trashSelectMode { trashSelectMode = true }
                    toggleTrashSelection(item.id)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundColor(isSelected ? Color(red: 0.04, green: 0.52, blue: 1.0) : .white.opacity(0.88))
                        .background(Circle().fill(.black.opacity(0.38)))
                }
                .padding(7)
            }
            .overlay(alignment: .bottomTrailing) {
                if !trashSelectMode {
                    Button {
                        Haptics.medium()
                        Task { await restoreTrash(ids: [item.id]) }
                    } label: {
                        Text("恢复")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .liquidGlassCapsule(tint: Color.green.opacity(0.38))
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                    .padding(7)
                }
            }
    }

    // MARK: - Trash Multi-Select Floating Liquid Glass Dock
    private var trashActionDock: some View {
        HStack(spacing: 4) {
            Button {
                Haptics.light()
                if selectedTrashIds.count == trashAssets.count {
                    selectedTrashIds.removeAll()
                } else {
                    selectedTrashIds = Set(trashAssets.map { $0.id })
                }
            } label: {
                Text(selectedTrashIds.count == trashAssets.count && !trashAssets.isEmpty ? "取消全选" : "全选")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
            }
            .buttonStyle(LiquidPressButtonStyle())

            GlassDivider()

            Button {
                Haptics.medium()
                let ids = Array(selectedTrashIds)
                Task { await restoreTrash(ids: ids) }
            } label: {
                Text("恢复 (\(selectedTrashIds.count))")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                    .padding(.horizontal, 14)
                    .frame(height: 44)
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)

            GlassDivider()

            Button {
                Haptics.medium()
                showDeleteSelectedAlert = true
            } label: {
                Text("永久删除")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .padding(.horizontal, 14)
                    .frame(height: 44)
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)
        }
        .padding(.horizontal, 8)
        .frame(height: 56)
        .liquidGlassCapsule()
    }

    // MARK: - Data Operations (Unified No-Startup-Refresh + Immich Infinite Stream + Progress Persistence)
    private func recordImmichCursor(_ assetId: String) {
        guard !assetId.isEmpty else { return }
        immichLastCursorId = assetId
        let s = settings
        immichCursorSyncTask?.cancel()
        immichCursorSyncTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            await HubAPI.shared.saveImmichProgress(settings: s, cursorId: assetId)
        }
    }

    private func syncImmichStreamMode() async {
        guard settings.mode == .hubServer else { return }
        if let prog = try? await HubAPI.shared.fetchImmichProgress(settings: settings) {
            await MainActor.run {
                immichStreamMode = prog.streamMode
                if !prog.cursorId.isEmpty {
                    immichLastCursorId = prog.cursorId
                }
            }
            return
        }
        if let enabled = try? await HubAPI.shared.fetchImmichStreamMode(settings: settings) {
            await MainActor.run {
                immichStreamMode = enabled
            }
        }
    }

    private func toggleImmichStreamMode() {
        let next = !immichStreamMode
        immichStreamMode = next
        showToast(next ? "已开启无限流式浏览：滑动到底部自动续补" : "已关闭无限流式浏览")
        let s = settings
        Task {
            try? await HubAPI.shared.setImmichStreamMode(settings: s, enabled: next)
            if next && randomAssets.count < 30 {
                await appendMoreImmichRandom()
            }
        }
    }

    private func appendMoreImmichRandom(fromViewer: Bool = false) async {
        guard immichStreamMode, settings.mode == .hubServer, !isAppendingStream else { return }
        if !fromViewer && Date().timeIntervalSince(lastGridStreamShiftAt) < 1.1 { return }
        await MainActor.run {
            isAppendingStream = true
            if !fromViewer { lastGridStreamShiftAt = Date() }
        }
        defer { Task { @MainActor in isAppendingStream = false } }

        let cap = max(10, settings.randomCount)
        let chunk = min(12, max(5, cap / 4))
        let recentIds = Array(Set(streamRecentIds.suffix(160) + randomAssets.map { $0.id }))
        do {
            let more = try await HubAPI.shared.fetchMoreRandom(settings: settings, count: chunk, exclude: recentIds, maxKeep: cap)
            if more.isEmpty { return }
            await MainActor.run {
                let seen = Set(randomAssets.map { $0.id })
                let toAdd = more.filter { !seen.contains($0.id) }
                if !toAdd.isEmpty {
                    randomAssets.append(contentsOf: toAdd)
                    streamRecentIds.append(contentsOf: toAdd.map { $0.id })
                    if streamRecentIds.count > 200 {
                        streamRecentIds.removeFirst(streamRecentIds.count - 200)
                    }
                }
                // Strictly keep visible list capped to randomCount (default 50) by sliding the head smoothly!
                if randomAssets.count > cap {
                    let excess = randomAssets.count - cap
                    if viewerOpen && !viewerIsTrash {
                        let dropN = min(excess, max(0, viewerIndex - 2))
                        if dropN > 0 {
                            randomAssets.removeFirst(dropN)
                            viewerIndex = max(0, viewerIndex - dropN)
                        }
                    } else {
                        randomAssets.removeFirst(excess)
                    }
                }
            }
        } catch {
            // Silent retry on next scroll/swipe
        }
    }

    private func loadRandom(forceRefresh: Bool = false) async {
        isLoadingRandom = true
        errorMessage = nil
        do {
            let list = try await HubAPI.shared.fetchRandom(settings: settings, forceRefresh: forceRefresh)
            await MainActor.run {
                randomAssets = list
                if forceRefresh {
                    if let first = list.first {
                        recordImmichCursor(first.id)
                    }
                    if viewerOpen && !viewerIsTrash {
                        viewerIndex = 0
                        if list.isEmpty { viewerOpen = false }
                    }
                } else if !immichLastCursorId.isEmpty, let matchIdx = list.firstIndex(where: { $0.id == immichLastCursorId }) {
                    viewerIndex = matchIdx
                    if !viewerOpen {
                        pendingScrollTargetId = immichLastCursorId
                    }
                } else if viewerOpen && !viewerIsTrash {
                    viewerIndex = 0
                    if list.isEmpty { viewerOpen = false }
                }
                isLoadingRandom = false
            }
        } catch {
            await MainActor.run {
                isLoadingRandom = false
                if settings.normalizedBaseURL.isEmpty {
                    errorMessage = "未在局域网自动发现 ImmichHub 服务\n请确认电脑端已启动，或在设置中填写外网地址"
                } else {
                    errorMessage = "无法连接服务器 (\(settings.activeRoute.label))\n\(error.localizedDescription)"
                }
            }
        }
    }

    private func refreshTrashCount() async {
        if let resp = try? await HubAPI.shared.fetchTrash(settings: settings, page: 1, size: 1) {
            await MainActor.run { trashTotal = resp.total }
        }
    }

    private func loadTrash(reset: Bool) async {
        if reset {
            trashPage = 1
            selectedTrashIds.removeAll()
        }
        isLoadingTrash = true
        do {
            let resp = try await HubAPI.shared.fetchTrash(settings: settings, page: trashPage, size: 100)
            await MainActor.run {
                trashAssets = reset ? resp.items : (trashAssets + resp.items)
                trashTotal = resp.total > 0 ? resp.total : trashAssets.count
                trashHasMore = (resp.nextPage != nil && !(resp.nextPage ?? "").isEmpty)
                isLoadingTrash = false
            }
        } catch {
            await MainActor.run {
                isLoadingTrash = false
                showToast("加载最近删除失败: \(error.localizedDescription)")
            }
        }
    }

    private func deleteRandomAsset(_ item: AssetItem) {
        guard let idx = randomAssets.firstIndex(where: { $0.id == item.id }) else { return }
        randomAssets.remove(at: idx)
        trashTotal += 1
        if viewerOpen && !viewerIsTrash {
            if randomAssets.isEmpty {
                viewerOpen = false
            } else if viewerIndex >= randomAssets.count {
                viewerIndex = randomAssets.count - 1
            }
        }
        Task {
            try? await HubAPI.shared.deleteAsset(settings: settings, assetId: item.id)
            await refreshTrashCount()
        }
    }

    private func toggleTrashSelection(_ id: String) {
        if selectedTrashIds.contains(id) {
            selectedTrashIds.remove(id)
        } else {
            selectedTrashIds.insert(id)
        }
    }

    private func restoreTrash(ids: [String]) async {
        guard !ids.isEmpty else { return }
        do {
            _ = try await HubAPI.shared.restoreTrash(settings: settings, ids: ids)
            let idSet = Set(ids)
            await MainActor.run {
                let restored = trashAssets.filter { idSet.contains($0.id) }
                trashAssets.removeAll { idSet.contains($0.id) }
                if !restored.isEmpty {
                    randomAssets.removeAll { idSet.contains($0.id) }
                    randomAssets.insert(contentsOf: restored, at: 0)
                }
                selectedTrashIds.subtract(idSet)
                trashTotal = max(0, trashTotal - ids.count)
                if viewerOpen && viewerIsTrash {
                    if trashAssets.isEmpty { viewerOpen = false }
                    else if viewerIndex >= trashAssets.count { viewerIndex = trashAssets.count - 1 }
                }
                Haptics.success()
                showToast("已恢复 \(ids.count) 张图片，已置顶到随机图库最前")
            }
        } catch {
            await MainActor.run { showToast("恢复失败: \(error.localizedDescription)") }
        }
    }

    private func permanentlyDeleteTrash(ids: [String]) async {
        guard !ids.isEmpty else { return }
        do {
            try await HubAPI.shared.permanentlyDelete(settings: settings, ids: ids)
            let idSet = Set(ids)
            await MainActor.run {
                trashAssets.removeAll { idSet.contains($0.id) }
                selectedTrashIds.subtract(idSet)
                trashTotal = max(0, trashTotal - ids.count)
                if viewerOpen && viewerIsTrash {
                    if trashAssets.isEmpty { viewerOpen = false }
                    else if viewerIndex >= trashAssets.count { viewerIndex = trashAssets.count - 1 }
                }
                showToast("已永久删除 \(ids.count) 张图片")
            }
        } catch {
            await MainActor.run { showToast("永久删除失败: \(error.localizedDescription)") }
        }
    }

    private func emptyTrash() async {
        do {
            _ = try await HubAPI.shared.emptyTrash(settings: settings)
            await MainActor.run {
                trashAssets.removeAll()
                selectedTrashIds.removeAll()
                trashTotal = 0
                trashSelectMode = false
                Haptics.success()
                showToast("回收站已清空")
            }
        } catch {
            await MainActor.run { showToast("清空失败: \(error.localizedDescription)") }
        }
    }

    private func replaceAssetId(oldId: String, newId: String) {
        if let idx = randomAssets.firstIndex(where: { $0.id == oldId }) {
            randomAssets[idx].id = newId
        }
        refreshToken += 1
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_300_000_000)
            await MainActor.run {
                if toastMessage == text {
                    withAnimation { toastMessage = nil }
                }
            }
        }
    }
}

// MARK: - Settings Sheet
struct SettingsSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) var dismiss
    let onSaved: () -> Void
    @State private var scanning = false
    @State private var tokenSyncEnabled = true
    @State private var tokenSyncLoaded = false
    @State private var tokenSyncBusy = false
    @State private var tokenSyncMsg = ""
    @State private var showDownloadUploadSettings = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接模式") {
                    Picker("模式", selection: $settings.modeRaw) {
                        ForEach(ConnectionMode.allCases) { m in
                            Text(m.title).tag(m.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if settings.mode == .hubServer {
                    Section {
                        HStack {
                            Text("当前状态")
                            Spacer()
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(settings.activeRoute == .lan ? Color.green : (settings.activeRoute == .external ? Color.blue : Color.orange))
                                    .frame(width: 8, height: 8)
                                Text(settings.activeRoute == .external ? "外网 (省流模式)" : settings.activeRoute.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(settings.activeRoute == .lan ? .green : (settings.activeRoute == .external ? .blue : .orange))
                            }
                        }
                        if !settings.activeResolvedURL.isEmpty {
                            HStack {
                                Text("当前链路")
                                Spacer()
                                Text(settings.activeResolvedURL)
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Picker("网络切换策略", selection: $settings.routePrefRaw) {
                            ForEach(RoutePreference.allCases) { p in
                                Text(p.title).tag(p.rawValue)
                            }
                        }
                        Picker("外网画质与省流", selection: $settings.wanQualityRaw) {
                            ForEach(WANImageQuality.allCases) { q in
                                Text(q.title).tag(q.rawValue)
                            }
                        }
                        Button {
                            scanning = true
                            Task {
                                await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
                                await MainActor.run { scanning = false }
                            }
                        } label: {
                            HStack {
                                Text(scanning ? "正在局域网自动发现…" : "重新自动检测网络")
                                Spacer()
                                if scanning { ProgressView() }
                            }
                        }
                        .disabled(scanning)
                    } header: {
                        Text("自动发现与内外网切换")
                    } footer: {
                        Text("局域网自动加载无损原图；外网由电脑端实时压缩为轻量化预览（默认约 75KB，较原预览再省 70%+ 流量），且关闭后台预加载、支持跨内外网复用本地缓存；单图顶部轻点「省流」可随时按需加载原图。")
                    }

                    Section {
                        TextField("局域网地址 (自动发现，可留空)", text: $settings.hubLANURL)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("外网转发地址 (例: http://host:18899)", text: $settings.hubExternalURL)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } header: {
                        Text("服务器地址")
                    } footer: {
                        Text("首次在局域网连接成功后，会自动从电脑端同步外网地址；若首次在外网使用可手动填入。")
                    }
                } else {
                    Section("直连 Immich 服务器") {
                        TextField("Immich 服务器地址", text: $settings.directImmichURL)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("Immich API Key", text: $settings.directAPIKey)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }

                Section {
                    HStack {
                        Text("网盘当前链路")
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(settings.olActiveRoute == .lan ? Color.green : (settings.olActiveRoute == .vps ? Color.blue : Color.orange))
                                .frame(width: 8, height: 8)
                            Text(settings.olActiveRoute.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(settings.olActiveRoute == .lan ? .green : (settings.olActiveRoute == .vps ? .blue : .orange))
                        }
                    }
                    if !settings.olActiveURL.isEmpty {
                        HStack {
                            Text("当前地址")
                            Spacer()
                            Text(settings.olActiveURL)
                                .font(.caption.monospaced())
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Picker("网盘连接方式", selection: $settings.olRoutePrefRaw) {
                        ForEach(OpenListRoutePreference.allCases) { p in
                            Text(p.title).tag(p.rawValue)
                        }
                    }
                    Toggle("流动补齐（删/藏后自动末尾补新图）", isOn: $settings.olRollingRefill)
                    TextField("VPS 网盘服务地址 (例: http://host:port)", text: $settings.olVPSURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("VPS 访问密钥 (Token)", text: $settings.olVPSToken)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        scanning = true
                        Task {
                            await NetworkRouteManager.shared.resolveOpenListRoute(settings: settings, force: true)
                            await MainActor.run { scanning = false }
                        }
                    } label: {
                        HStack {
                            Text(scanning ? "正在检测网盘线路…" : "重新检测网盘线路")
                            Spacer()
                            if scanning { ProgressView() }
                        }
                    }
                    .disabled(scanning)

                    Toggle("自动同步 123 Token 到 VPS", isOn: Binding(
                        get: { tokenSyncEnabled },
                        set: { newVal in
                            tokenSyncEnabled = newVal
                            Task {
                                if let st = try? await OpenListAPI.shared.setTokenSyncEnabled(settings: settings, enabled: newVal) {
                                    await MainActor.run {
                                        tokenSyncEnabled = st.enabled ?? newVal
                                        tokenSyncMsg = newVal ? "已开启每 6 小时自动同步" : "已关闭自动同步"
                                    }
                                } else {
                                    await MainActor.run {
                                        tokenSyncMsg = "需电脑端在线才可修改自动同步开关"
                                    }
                                }
                            }
                        }
                    ))

                    Button {
                        tokenSyncBusy = true
                        tokenSyncMsg = "正在从电脑端同步到 VPS…"
                        Task {
                            do {
                                let res = try await OpenListAPI.shared.triggerTokenSyncNow(settings: settings, force: true)
                                await MainActor.run {
                                    tokenSyncBusy = false
                                    tokenSyncMsg = res.message ?? res.detail ?? (res.ok == true ? "同步成功" : "同步失败")
                                    if res.ok == true { Haptics.success() }
                                }
                            } catch {
                                await MainActor.run {
                                    tokenSyncBusy = false
                                    tokenSyncMsg = "同步失败（需电脑端在线）: \(error.localizedDescription)"
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text(tokenSyncBusy ? "正在同步 123 Token…" : "立即同步 123 Token 到 VPS")
                            Spacer()
                            if tokenSyncBusy { ProgressView() }
                        }
                    }
                    .disabled(tokenSyncBusy)

                    if !tokenSyncMsg.isEmpty {
                        Text(tokenSyncMsg)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("OpenList 网盘筛选")
                } footer: {
                    Text("自动模式优先使用局域网电脑端 OpenList（展示无损原图且支持电脑 GPU 智能去背）；电脑关机或外出时无缝切到 VPS OpenList（展示省流缩略图，收藏后自动排队待电脑上线传回 Immich）。首次在局域网连接会自动同步 VPS 地址与密钥。")
                }

                Section("下载页上传 Immich 默认设置") {
                    Button {
                        showDownloadUploadSettings = true
                    } label: {
                        HStack {
                            Text("目标相册")
                                .foregroundColor(.primary)
                            Spacer()
                            Text(settings.dlUploadAlbumName.isEmpty ? "仅入库（不加相册）" : settings.dlUploadAlbumName)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                    Toggle("上传时默认加为喜爱", isOn: $settings.dlUploadFavorite)
                    Toggle("上传成功后自动删除本地副本", isOn: $settings.dlDeleteAfterImmichUpload)
                }

                Section("浏览偏好") {
                    Stepper("每次随机抽取: \(settings.randomCount) 张", value: $settings.randomCount, in: 10...200, step: 10)
                    Stepper("网格列数: \(settings.gridColumns) 列", value: $settings.gridColumns, in: 2...4)
                }

                Section("关于") {
                    HStack {
                        Text("应用版本")
                        Spacer()
                        Text(HubSettings.appVersionString)
                            .foregroundColor(.secondary)
                    }
                    Button("清空本地图片缓存", role: .destructive) {
                        HubAPI.shared.clearImageCache()
                        OpenListAPI.shared.clearCache()
                    }
                }
            }
            .navigationTitle("ImmichHub 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            async let r1: Void = NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
                            async let r2: Void = NetworkRouteManager.shared.resolveOpenListRoute(settings: settings, force: true)
                            _ = await (r1, r2)
                            onSaved()
                            dismiss()
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showDownloadUploadSettings) {
            DownloadsUploadSettingsSheet()
                .environmentObject(settings)
        }
        .task {
            if !tokenSyncLoaded, let st = try? await OpenListAPI.shared.fetchTokenSyncStatus(settings: settings) {
                await MainActor.run {
                    tokenSyncLoaded = true
                    tokenSyncEnabled = st.enabled ?? true
                    if let err = st.last_error, !err.isEmpty {
                        tokenSyncMsg = "上次异常: \(err)"
                    } else if let s = st.last_status, !s.isEmpty {
                        tokenSyncMsg = s
                    }
                }
            }
        }
    }
}
