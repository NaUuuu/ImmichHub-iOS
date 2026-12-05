import SwiftUI

enum MainTab: String {
    case random
    case trash
}

struct ContentView: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.scenePhase) private var scenePhase

    @State private var activeTab: MainTab = .random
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
    @State private var showEmptyTrashAlert = false
    @State private var showDeleteSelectedAlert = false

    private var gridColumns: [GridItem] {
        let count = max(2, min(4, settings.gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: 6), count: count)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Main Grid Scroll Area
            Group {
                if activeTab == .random {
                    randomGridView
                } else {
                    trashGridView
                }
            }

            // Floating Top Liquid Glass Bar
            VStack {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                Spacer()

                if let msg = toastMessage {
                    Text(msg)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
                        .padding(.bottom, activeTab == .trash && trashSelectMode ? 8 : 16)
                        .transition(.opacity)
                }

                if activeTab == .trash && (trashSelectMode || !selectedTrashIds.isEmpty) {
                    trashActionDock
                        .padding(.bottom, 12)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            NetworkRouteManager.shared.startMonitoring(settings: settings) {
                Task {
                    await loadRandom()
                    await refreshTrashCount()
                }
            }
            await NetworkRouteManager.shared.resolveBestRoute(settings: settings)
            await loadRandom()
            await refreshTrashCount()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                Task {
                    let prev = settings.activeResolvedURL
                    await NetworkRouteManager.shared.resolveBestRoute(settings: settings)
                    if settings.activeResolvedURL != prev || randomAssets.isEmpty {
                        await loadRandom()
                        await refreshTrashCount()
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $viewerOpen) {
            PhotoViewerView(
                items: viewerIsTrash ? $trashAssets : $randomAssets,
                currentIndex: $viewerIndex,
                isTrashMode: viewerIsTrash,
                onClose: { viewerOpen = false },
                onRefresh: { Task { await loadRandom() } },
                onDelete: { item in deleteRandomAsset(item) },
                onRestore: { item in Task { await restoreTrash(ids: [item.id]) } },
                onPermDelete: { item in Task { await permanentlyDeleteTrash(ids: [item.id]) } },
                onAssetReplaced: { oldId, newId in
                    replaceAssetId(oldId: oldId, newId: newId)
                }
            )
            .environmentObject(settings)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(onSaved: {
                Task {
                    await loadRandom()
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

    // MARK: - Floating Top Bar
    private var topBar: some View {
        HStack(spacing: 8) {
            // Segmented Pill: Random | Recently Deleted
            HStack(spacing: 2) {
                tabPillButton(title: "随机", count: randomAssets.count, tab: .random)
                tabPillButton(title: "最近删除", count: trashTotal, tab: .trash)
            }
            .padding(4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))

            Spacer(minLength: 4)

            if activeTab == .random {
                Button {
                    Haptics.light()
                    Task { await loadRandom() }
                } label: {
                    HStack(spacing: 5) {
                        if isLoadingRandom {
                            ProgressView().tint(.white).scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        Text("刷新")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
                }
                .disabled(isLoadingRandom)
            } else {
                Button {
                    Haptics.light()
                    trashSelectMode.toggle()
                    if !trashSelectMode { selectedTrashIds.removeAll() }
                } label: {
                    Text(trashSelectMode ? "完成" : "多选")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
                }

                Button {
                    Haptics.medium()
                    showEmptyTrashAlert = true
                } label: {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.red)
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.8))
                }
            }

            Button {
                Haptics.light()
                showSettings = true
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(routeBadgeColor)
                        .frame(width: 7, height: 7)
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 11)
                .frame(height: 40)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.22), lineWidth: 0.8))
            }
        }
    }

    private var routeBadgeColor: Color {
        switch settings.activeRoute {
        case .lan: return .green
        case .external: return .blue
        case .discovering: return .orange
        case .offline: return .red
        }
    }

    private func tabPillButton(title: String, count: Int, tab: MainTab) -> some View {
        Button {
            Haptics.light()
            withAnimation(.easeInOut(duration: 0.18)) {
                activeTab = tab
            }
            if tab == .trash {
                Task { await loadTrash(reset: true) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.white.opacity(activeTab == tab ? 0.22 : 0.10), in: Capsule())
            }
            .foregroundColor(activeTab == tab ? .white : .white.opacity(0.65))
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(activeTab == tab ? .white.opacity(0.20) : .clear, in: Capsule())
        }
    }

    // MARK: - Random Gallery Grid
    private var randomGridView: some View {
        ScrollView {
            if let err = errorMessage, randomAssets.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 38))
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("自动搜索") {
                            Task {
                                await NetworkRouteManager.shared.resolveBestRoute(settings: settings)
                                await loadRandom()
                                await refreshTrashCount()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("服务器设置") { showSettings = true }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 140)
                .padding(.horizontal, 28)
            } else if randomAssets.isEmpty && !isLoadingRandom {
                Text("暂无图片，点击右上角刷新抽取")
                    .foregroundColor(.secondary)
                    .padding(.top, 160)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(Array(randomAssets.enumerated()), id: \.element.id) { idx, item in
                        ZStack(alignment: .topTrailing) {
                            AsyncAssetImage(assetId: item.id, kind: "thumb", contentMode: .fill, refreshToken: refreshToken)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .aspectRatio(0.78, contentMode: .fill)
                                .clipped()
                                .cornerRadius(14)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(.white.opacity(0.12), lineWidth: 0.6)
                                )
                                .onTapGesture {
                                    viewerIsTrash = false
                                    viewerIndex = idx
                                    viewerOpen = true
                                }

                            Button {
                                Haptics.medium()
                                deleteRandomAsset(item)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(.white)
                                    .frame(width: 26, height: 26)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.6))
                            }
                            .padding(6)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 60)
                .padding(.bottom, 30)
            }
        }
        .refreshable {
            await loadRandom()
        }
    }

    // MARK: - Recently Deleted / Trash Grid
    private var trashGridView: some View {
        ScrollView {
            if trashAssets.isEmpty && !isLoadingTrash {
                VStack(spacing: 10) {
                    Image(systemName: "trash")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary)
                    Text("最近删除为空")
                        .foregroundColor(.secondary)
                }
                .padding(.top, 160)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(Array(trashAssets.enumerated()), id: \.element.id) { idx, item in
                        let isSelected = selectedTrashIds.contains(item.id)
                        ZStack {
                            AsyncAssetImage(assetId: item.id, kind: "thumb", contentMode: .fill, refreshToken: refreshToken)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .aspectRatio(0.78, contentMode: .fill)
                                .clipped()
                                .cornerRadius(14)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(isSelected ? Color.blue : .white.opacity(0.14), lineWidth: isSelected ? 3 : 0.6)
                                )
                                .scaleEffect(isSelected ? 0.95 : 1.0)
                                .animation(.spring(response: 0.2), value: isSelected)
                                .onTapGesture {
                                    if trashSelectMode {
                                        toggleTrashSelection(item.id)
                                    } else {
                                        viewerIsTrash = true
                                        viewerIndex = idx
                                        viewerOpen = true
                                    }
                                }

                            VStack {
                                HStack {
                                    Spacer()
                                    Button {
                                        Haptics.light()
                                        if !trashSelectMode { trashSelectMode = true }
                                        toggleTrashSelection(item.id)
                                    } label: {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 22))
                                            .foregroundColor(isSelected ? .blue : .white.opacity(0.85))
                                            .background(Circle().fill(.black.opacity(0.35)))
                                    }
                                    .padding(7)
                                }
                                Spacer()
                                if !trashSelectMode {
                                    HStack {
                                        Spacer()
                                        Button {
                                            Haptics.medium()
                                            Task { await restoreTrash(ids: [item.id]) }
                                        } label: {
                                            Text("恢复")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.green.opacity(0.65), in: Capsule())
                                        }
                                        .padding(7)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 60)
                .padding(.bottom, 96)

                if trashHasMore {
                    Button {
                        trashPage += 1
                        Task { await loadTrash(reset: false) }
                    } label: {
                        Text(isLoadingTrash ? "加载中…" : "加载更多")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.bottom, 90)
                }
            }
        }
        .refreshable {
            await loadTrash(reset: true)
        }
    }

    // MARK: - Trash Multi-Select Bottom Dock
    private var trashActionDock: some View {
        HStack(spacing: 6) {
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
                    .frame(height: 40)
            }

            Divider().frame(height: 20).background(.white.opacity(0.25))

            Button {
                Haptics.medium()
                let ids = Array(selectedTrashIds)
                Task { await restoreTrash(ids: ids) }
            } label: {
                Text("恢复 (\(selectedTrashIds.count))")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.green)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
            }
            .disabled(selectedTrashIds.isEmpty)

            Divider().frame(height: 20).background(.white.opacity(0.25))

            Button {
                Haptics.medium()
                showDeleteSelectedAlert = true
            } label: {
                Text("永久删除")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.red)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
            }
            .disabled(selectedTrashIds.isEmpty)
        }
        .padding(.horizontal, 8)
        .frame(height: 52)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.9))
    }

    // MARK: - Data Operations
    private func loadRandom() async {
        isLoadingRandom = true
        errorMessage = nil
        do {
            let list = try await HubAPI.shared.fetchRandom(settings: settings)
            await MainActor.run {
                randomAssets = list
                if viewerOpen && !viewerIsTrash {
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
                trashAssets.removeAll { idSet.contains($0.id) }
                selectedTrashIds.subtract(idSet)
                trashTotal = max(0, trashTotal - ids.count)
                if viewerOpen && viewerIsTrash {
                    if trashAssets.isEmpty { viewerOpen = false }
                    else if viewerIndex >= trashAssets.count { viewerIndex = trashAssets.count - 1 }
                }
                Haptics.success()
                showToast("已恢复 \(ids.count) 张图片")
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
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_300_000_000)
            await MainActor.run {
                if toastMessage == text { withAnimation { toastMessage = nil } }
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
                            Text(settings.activeRoute.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(settings.activeRoute == .lan ? .green : (settings.activeRoute == .external ? .blue : .orange))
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
                        Button {
                            scanning = true
                            Task {
                                await NetworkRouteManager.shared.resolveBestRoute(settings: settings)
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
                        Text("在局域网 Wi-Fi 下自动通过 Bonjour / UDP 发现并连接电脑端；切换到移动网络或离开局域网时自动切换至外网转发链接。")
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
                    }
                }
            }
            .navigationTitle("ImmichHub 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            await NetworkRouteManager.shared.resolveBestRoute(settings: settings)
                            onSaved()
                            dismiss()
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
