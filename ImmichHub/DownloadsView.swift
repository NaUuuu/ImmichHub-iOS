import SwiftUI
import UIKit

// MARK: - Local Async Thumbnail Tile (100% Offline, Off-Thread Decoded)

private struct DownloadedThumbTile: View {
    let item: DownloadedPhoto
    @ObservedObject var downloads: LocalDownloadsManager
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let img = image ?? downloads.cachedThumb(for: item) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity.animation(.easeOut(duration: 0.14)))
            } else {
                Color.white.opacity(0.06)
                ProgressView()
                    .tint(.white.opacity(0.4))
                    .scaleEffect(0.7)
            }
        }
        .task(id: "\(item.id)|\(item.revision)") {
            let loaded = await downloads.loadThumbnail(for: item)
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}

enum DownloadsSubTab: String {
    case downloads
    case trash
}

// MARK: - Unified Offline Downloads Space View (Source Filter + Zero-Alert Delete + Countdown Recycle Bin + Immich Upload)

struct DownloadsSpaceView: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var downloads = LocalDownloadsManager.shared
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    @ObservedObject private var uploadQueue = LocalImmichUploadQueue.shared
    let onOpenSettings: () -> Void

    @State private var subTab: DownloadsSubTab = .downloads
    @State private var selectedSource: String? = nil // nil = 全部
    @State private var selectMode = false
    @State private var selectedIds: Set<String> = []
    @State private var trashSelectMode = false
    @State private var selectedTrashIds: Set<String> = []

    @State private var viewerOpen = false
    @State private var viewerIsTrash = false
    @State private var viewerIndex = 0
    @State private var sharePayload: SharePayload?
    @State private var showEmptyTrashAlert = false
    @State private var showVPSQueueSheet = false
    @State private var showUploadSettingsSheet = false
    @State private var isBatchWorking = false
    @State private var toastMessage: String?

    private var gridColumns: [GridItem] {
        let count = max(2, min(4, settings.gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    private var filteredItems: [DownloadedPhoto] {
        downloads.items(filteredBy: selectedSource)
    }

    private var ttlShortLabel: String {
        let m = downloads.trashTTLMinutes
        if m >= 60 && m % 60 == 0 { return "\(m / 60)小时" }
        return "\(m)分钟"
    }

    var body: some View {
        ZStack {
            // Keep both Downloads & Trash grids mounted so switching tabs preserves scroll position cleanly
            downloadsGridView
                .opacity(subTab == .downloads ? 1 : 0)
                .allowsHitTesting(subTab == .downloads)

            trashGridView
                .opacity(subTab == .trash ? 1 : 0)
                .allowsHitTesting(subTab == .trash)

            // Progressive Top Blur Shield
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.82), location: 0.0),
                        .init(color: .black.opacity(0.36), location: 0.58),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: (subTab == .downloads && !downloads.items.isEmpty) ? 156 : 118)
                .allowsHitTesting(false)
                Spacer()
            }
            .ignoresSafeArea(edges: .top)

            // Floating HUD
            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)

                if subTab == .downloads && !downloads.items.isEmpty {
                    sourceFilterBar
                        .padding(.top, 8)
                }

                Spacer()

                if let msg = toastMessage {
                    let hasDock = (subTab == .downloads && (selectMode || !selectedIds.isEmpty))
                        || (subTab == .trash && (trashSelectMode || !selectedTrashIds.isEmpty))
                    Text(msg)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, hasDock ? 10 : 76)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if subTab == .downloads && (selectMode || !selectedIds.isEmpty) {
                    batchActionDock
                        .padding(.horizontal, 12)
                        .padding(.bottom, 74)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if subTab == .trash && (trashSelectMode || !selectedTrashIds.isEmpty) {
                    trashActionDock
                        .padding(.horizontal, 12)
                        .padding(.bottom, 74)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .onAppear {
            downloads.purgeExpiredTrash()
        }
        .onChange(of: downloads.items.count) { _ in
            if let src = selectedSource, downloads.items(filteredBy: src).isEmpty {
                selectedSource = nil
            }
            let validIds = Set(filteredItems.map { $0.id })
            selectedIds = selectedIds.intersection(validIds)
            if filteredItems.isEmpty { selectMode = false }
        }
        .onChange(of: downloads.trashItems.count) { _ in
            let validTrash = Set(downloads.trashItems.map { $0.id })
            selectedTrashIds = selectedTrashIds.intersection(validTrash)
            if downloads.trashItems.isEmpty { trashSelectMode = false }
        }
        .fullScreenCover(isPresented: $viewerOpen) {
            DownloadedPhotoViewerView(
                downloads: downloads,
                sourceFilter: viewerIsTrash ? nil : selectedSource,
                isTrashMode: viewerIsTrash,
                currentIndex: $viewerIndex,
                onClose: { viewerOpen = false },
                onOpenTrash: {
                    viewerOpen = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        subTab = .trash
                        selectMode = false
                        selectedIds.removeAll()
                    }
                    downloads.purgeExpiredTrash()
                }
            )
            .environmentObject(settings)
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: payload.fileURLs)
        }
        .sheet(isPresented: $showVPSQueueSheet) {
            VPSPendingDownloadsSheet()
                .environmentObject(settings)
        }
        .sheet(isPresented: $showUploadSettingsSheet) {
            DownloadsUploadSettingsSheet()
                .environmentObject(settings)
        }
        .onChange(of: uploadQueue.lastResultToken) { _ in
            if let msg = uploadQueue.lastResultMessage, !msg.isEmpty {
                showToast(msg)
            }
        }
        .alert("立即清空下载回收站？", isPresented: $showEmptyTrashAlert) {
            Button("取消", role: .cancel) {}
            Button("彻底清空", role: .destructive) {
                let n = downloads.emptyTrash()
                selectedTrashIds.removeAll()
                trashSelectMode = false
                Haptics.success()
                showToast("已彻底清空 \(n) 张本地图片")
            }
        } message: {
            Text("将立刻永久删除下载回收站中的全部 \(downloads.trashItems.count) 张本地图片，无法恢复。")
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 6) {
            // Left: Sub-tab Pill (下载 | 回收)
            HStack(spacing: 2) {
                subTabButton(title: "下载", count: downloads.items.count, tab: .downloads)
                subTabButton(title: "回收", count: downloads.trashItems.count, tab: .trash)
            }
            .padding(3)
            .liquidGlassCapsule()

            Spacer(minLength: 4)

            if subTab == .trash {
                // Countdown auto-delete TTL picker
                Menu {
                    Section("自动彻底删除倒计时") {
                        ForEach([5, 15, 30, 60, 180, 1440], id: \.self) { mins in
                            Button {
                                Haptics.light()
                                downloads.setTrashTTL(minutes: mins)
                                showToast("下载回收站自动删除已设为 \(formatTTLOption(mins))")
                            } label: {
                                HStack {
                                    Text("\(formatTTLOption(mins))后自动删除")
                                    if downloads.trashTTLMinutes == mins {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    if !downloads.trashItems.isEmpty {
                        Divider()
                        Button(role: .destructive) {
                            Haptics.medium()
                            showEmptyTrashAlert = true
                        } label: {
                            Label("立即清空回收站 (\(downloads.trashItems.count))", systemImage: "trash.slash")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.72, blue: 0.28))
                        Text(ttlShortLabel)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 42)
                    .contentShape(Capsule())
                    .liquidGlassCapsule()
                }

                if !downloads.trashItems.isEmpty {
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
                            .contentShape(Capsule())
                            .liquidGlassCapsule(tint: trashSelectMode ? Color.blue.opacity(0.32) : .clear)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
            } else {
                Button {
                    Haptics.light()
                    showUploadSettingsSheet = true
                } label: {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(settings.dlUploadAlbumName.isEmpty && !settings.dlDeleteAfterImmichUpload ? .white : Color(red: 0.35, green: 0.82, blue: 1.0))
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())

                if !filteredItems.isEmpty {
                    Button {
                        Haptics.light()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                            selectMode.toggle()
                            if !selectMode { selectedIds.removeAll() }
                        }
                    } label: {
                        Text(selectMode ? "完成" : "多选")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 42)
                            .contentShape(Capsule())
                            .liquidGlassCapsule(tint: selectMode ? Color.blue.opacity(0.32) : .clear)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
            }

            Button {
                Haptics.light()
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())
        }
    }

    private func subTabButton(title: String, count: Int, tab: DownloadsSubTab) -> some View {
        let active = (subTab == tab)
        return Button {
            Haptics.light()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                subTab = tab
                selectMode = false
                selectedIds.removeAll()
                trashSelectMode = false
                selectedTrashIds.removeAll()
            }
            if tab == .trash {
                downloads.purgeExpiredTrash()
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 13.5, weight: active ? .bold : .medium))
                    .foregroundColor(active ? .white : .white.opacity(0.68))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(active ? .white : .white.opacity(0.72))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(
                            (tab == .trash && count > 0 ? Color.orange.opacity(active ? 0.45 : 0.28) : Color.white.opacity(active ? 0.24 : 0.14)),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(active ? Color.white.opacity(0.20) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func formatTTLOption(_ mins: Int) -> String {
        if mins >= 60 && mins % 60 == 0 { return "\(mins / 60) 小时" }
        return "\(mins) 分钟"
    }

    // MARK: - Source Category Filter Bar

    private var sourceFilterBar: some View {
        let sources = downloads.availableSources
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                sourceFilterPill(
                    title: "全部",
                    count: downloads.items.count,
                    sizeText: downloads.formattedTotalSize,
                    isSelected: selectedSource == nil
                ) {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                        selectedSource = nil
                        selectedIds.removeAll()
                    }
                }

                ForEach(sources, id: \.source) { entry in
                    sourceFilterPill(
                        title: entry.source,
                        count: entry.count,
                        sizeText: nil,
                        isSelected: selectedSource == entry.source
                    ) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                            selectedSource = (selectedSource == entry.source) ? nil : entry.source
                            selectedIds.removeAll()
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
        }
    }

    private func sourceFilterPill(title: String, count: Int, sizeText: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            action()
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .bold : .semibold))
                    .foregroundColor(isSelected ? .white : .white.opacity(0.78))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(isSelected ? .white : .white.opacity(0.66))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.white.opacity(isSelected ? 0.26 : 0.12), in: Capsule())
                if let sz = sizeText, !sz.isEmpty {
                    Text(sz)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.58))
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .liquidGlassCapsule(tint: isSelected ? Color.blue.opacity(0.34) : .clear)
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? Color(red: 0.35, green: 0.78, blue: 1.0).opacity(0.65) : .clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(LiquidPressButtonStyle(scale: 0.95))
    }

    // MARK: - Pending VPS Downloads Banner

    @ViewBuilder
    private var vpsPendingBanner: some View {
        if !vpsDownloads.items.isEmpty {
            Button {
                Haptics.light()
                showVPSQueueSheet = true
            } label: {
                HStack(spacing: 10) {
                    if vpsDownloads.isDownloading {
                        ProgressView()
                            .tint(Color(red: 0.35, green: 0.78, blue: 1.0))
                            .scaleEffect(0.85)
                    } else if settings.olActiveRoute == .lan && (vpsDownloads.failedCount > 0 || vpsDownloads.retryWaitCount > 0) {
                        Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.orange)
                    } else if settings.olActiveRoute == .lan {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.80, blue: 0.30))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(vpsBannerTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(vpsBannerSubtitle)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if settings.olActiveRoute == .lan && !vpsDownloads.isDownloading && (vpsDownloads.failedCount > 0 || vpsDownloads.retryWaitCount > 0) {
                        Text("重试")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.45), in: Capsule())
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.5))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(vpsDownloads.isDownloading ? Color.blue.opacity(0.22) : Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(.white.opacity(0.14), lineWidth: 0.8)
                        )
                )
            }
            .buttonStyle(LiquidPressButtonStyle(scale: 0.98))
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
    }

    private var vpsBannerTitle: String {
        if vpsDownloads.isDownloading {
            return "正在从局域网下载 VPS 收藏 · 剩余 \(vpsDownloads.activeCount) 张"
        }
        if settings.olActiveRoute == .lan {
            if vpsDownloads.failedCount > 0 || vpsDownloads.retryWaitCount > 0 {
                return "\(vpsDownloads.totalPendingCount) 张 VPS 收藏待处理（点击查看或重试）"
            }
            return "准备从局域网下载 \(vpsDownloads.activeCount) 张 VPS 收藏"
        }
        return "\(vpsDownloads.activeCount) 张 VPS 收藏等待切回局域网自动下载"
    }

    private var vpsBannerSubtitle: String {
        if vpsDownloads.isDownloading {
            return "下载验证完成后将自动删除网盘原图，可随时上传到 Immich"
        }
        if settings.olActiveRoute == .lan {
            return "网络波动或退出 App 均会在合适时机自动续传与重试"
        }
        return "当前未在局域网网盘模式，切回局域网后自动下载并删原图"
    }

    // MARK: - Downloads Grid

    @ViewBuilder
    private var immichUploadProgressBanner: some View {
        if uploadQueue.isUploading {
            HStack(spacing: 10) {
                ProgressView()
                    .tint(Color(red: 0.35, green: 0.85, blue: 1.0))
                    .scaleEffect(0.85)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在后台上传到 Immich · \(uploadQueue.doneInBatch) / \(uploadQueue.totalInBatch)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if !uploadQueue.currentFileName.isEmpty {
                        Text(uploadQueue.currentFileName)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.blue.opacity(0.22))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color(red: 0.35, green: 0.85, blue: 1.0).opacity(0.35), lineWidth: 0.8)
                    )
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
    }

    private var downloadsGridView: some View {
        let displayItems = filteredItems
        return ScrollView {
            VStack(spacing: 0) {
                immichUploadProgressBanner
                vpsPendingBanner

                if downloads.items.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 44, weight: .light))
                            .foregroundColor(.white.opacity(0.35))
                        Text("暂无已下载的图片")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.72))
                        Text("在 Immich、网盘筛选或 AI 去背中点击「下载」，或在 VPS 模式下点击「收藏」并切回局域网，图片会保存在此处，支持按来源分类、离线编辑、回收站防误删及上传到 Immich")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.45))
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }
                    .padding(.top, vpsDownloads.items.isEmpty ? 100 : 48)
                    .padding(.horizontal, 34)
                } else if displayItems.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 38, weight: .light))
                            .foregroundColor(.white.opacity(0.35))
                        Text("该来源分类暂无图片")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.72))
                    }
                    .padding(.top, 96)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(Array(displayItems.enumerated()), id: \.element.id) { idx, item in
                            let selected = selectedIds.contains(item.id)
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(
                                    DownloadedThumbTile(item: item, downloads: downloads)
                                        .allowsHitTesting(false)
                                )
                                .overlay(alignment: .bottomLeading) {
                                    Text(item.source)
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.92))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.58), in: Capsule())
                                        .padding(6)
                                }
                                .overlay(alignment: .topLeading) {
                                    if uploadQueue.uploadingIds.contains(item.id) {
                                        HStack(spacing: 4) {
                                            ProgressView().tint(.white).scaleEffect(0.55)
                                            Text("上传中")
                                                .font(.system(size: 9, weight: .bold))
                                        }
                                        .foregroundColor(Color(red: 0.35, green: 0.85, blue: 1.0))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.68), in: Capsule())
                                        .padding(6)
                                    } else if item.uploadedToImmich == true {
                                        HStack(spacing: 3) {
                                            Image(systemName: "checkmark.icloud.fill")
                                                .font(.system(size: 9.5, weight: .bold))
                                            Text("已入库")
                                                .font(.system(size: 9, weight: .bold))
                                        }
                                        .foregroundColor(Color(red: 0.30, green: 0.90, blue: 0.45))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.62), in: Capsule())
                                        .padding(6)
                                    }
                                }
                                .overlay(alignment: .topTrailing) {
                                    if selectMode {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 22))
                                            .foregroundStyle(selected ? .white : .white.opacity(0.75), selected ? Color.blue : Color.black.opacity(0.45))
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
                                    if selectMode {
                                        if selected { selectedIds.remove(item.id) }
                                        else { selectedIds.insert(item.id) }
                                    } else {
                                        viewerIsTrash = false
                                        viewerIndex = idx
                                        viewerOpen = true
                                    }
                                }
                                .onLongPressGesture(minimumDuration: 0.35) {
                                    Haptics.medium()
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                                        selectMode = true
                                        selectedIds.insert(item.id)
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }
            .padding(.top, downloads.items.isEmpty ? 64 : 104)
            .padding(.bottom, selectMode ? 148 : 96)
        }
    }

    // MARK: - Downloads Recycle Bin Grid (Live Countdown Auto-Purge)

    private var trashGridView: some View {
        ScrollView {
            if downloads.trashItems.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "trash.circle")
                        .font(.system(size: 44, weight: .light))
                        .foregroundColor(.white.opacity(0.35))
                    Text("下载回收站为空")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.72))
                    Text("在下载页面删除的图片会先暂存在此处，默认 \(ttlShortLabel) 后自动彻底删除；倒计时结束前可随时一键恢复")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                }
                .padding(.top, 155)
                .padding(.horizontal, 34)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let nowTs = context.date.timeIntervalSince1970
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(Array(downloads.trashItems.enumerated()), id: \.element.id) { idx, tItem in
                            let selected = selectedTrashIds.contains(tItem.id)
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(
                                    DownloadedThumbTile(item: tItem.photo, downloads: downloads)
                                        .allowsHitTesting(false)
                                )
                                .overlay(alignment: .topLeading) {
                                    Text(tItem.photo.source)
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.9))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.58), in: Capsule())
                                        .padding(6)
                                }
                                .overlay(alignment: .bottomLeading) {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: "clock")
                                            .font(.system(size: 9.5, weight: .bold))
                                        Text(tItem.remainingBadge(at: nowTs))
                                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.orange.opacity(0.78), in: Capsule())
                                    .padding(6)
                                }
                                .overlay(alignment: .topTrailing) {
                                    if trashSelectMode {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 22))
                                            .foregroundStyle(selected ? .white : .white.opacity(0.75), selected ? Color.blue : Color.black.opacity(0.45))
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
                                        if selected { selectedTrashIds.remove(tItem.id) }
                                        else { selectedTrashIds.insert(tItem.id) }
                                    } else {
                                        viewerIsTrash = true
                                        viewerIndex = idx
                                        viewerOpen = true
                                    }
                                }
                                .onLongPressGesture(minimumDuration: 0.35) {
                                    Haptics.medium()
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                                        trashSelectMode = true
                                        selectedTrashIds.insert(tItem.id)
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 64)
                    .padding(.bottom, trashSelectMode ? 148 : 96)
                    .onChange(of: Int(nowTs)) { _ in
                        if downloads.trashItems.contains(where: { $0.expireAt <= nowTs }) {
                            downloads.purgeExpiredTrash()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Floating Batch Action Dock (Downloads)

    private var batchActionDock: some View {
        let currentVisible = filteredItems
        let allSelected = !currentVisible.isEmpty && selectedIds.count == currentVisible.count
        return HStack(spacing: 2) {
            Button {
                Haptics.light()
                if allSelected {
                    selectedIds.removeAll()
                } else {
                    selectedIds = Set(currentVisible.map { $0.id })
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                    Text(allSelected ? "全不选" : "全选")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(minWidth: 50, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())

            GlassDivider()

            Button {
                guard !selectedIds.isEmpty else { return }
                let chosen = currentVisible.filter { selectedIds.contains($0.id) }
                guard !chosen.isEmpty else { return }
                let added = uploadQueue.enqueue(items: chosen, settings: settings)
                selectedIds.removeAll()
                selectMode = false
                Haptics.light()
                if added > 0 {
                    let target = settings.dlUploadAlbumName.isEmpty ? "Immich" : "相册「\(settings.dlUploadAlbumName)」"
                    showToast("已开始后台上传 \(added) 张到 \(target)")
                } else {
                    showToast("所选图片已在上传队列中")
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                    Text("传Immich")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 0.38, green: 0.85, blue: 0.98))
                .frame(minWidth: 62, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedIds.isEmpty || isBatchWorking)

            GlassDivider()

            Button {
                guard !selectedIds.isEmpty else { return }
                Haptics.light()
                let urls = downloads.shareURLs(for: selectedIds)
                if urls.isEmpty {
                    showToast("未找到可分享的本地文件")
                } else {
                    sharePayload = SharePayload(fileURLs: urls)
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                    Text("分享")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                .frame(minWidth: 52, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedIds.isEmpty || isBatchWorking)

            GlassDivider()

            Button {
                guard !selectedIds.isEmpty, !isBatchWorking else { return }
                let ids = selectedIds
                isBatchWorking = true
                Haptics.light()
                Task {
                    do {
                        let saved = try await downloads.saveBatchToPhotos(ids: ids)
                        await MainActor.run {
                            isBatchWorking = false
                            Haptics.success()
                            showToast("已批量保存 \(saved) 张到系统相册")
                        }
                    } catch {
                        await MainActor.run {
                            isBatchWorking = false
                            showToast("保存相册失败: \(error.localizedDescription)")
                        }
                    }
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "photo.badge.arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                    Text("存相册")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                .frame(minWidth: 54, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedIds.isEmpty || isBatchWorking)

            GlassDivider()

            Button {
                guard !selectedIds.isEmpty else { return }
                let ids = selectedIds
                let moved = downloads.softDeletePhotos(ids: ids)
                selectedIds.removeAll()
                if filteredItems.isEmpty { selectMode = false }
                Haptics.light()
                showToast("已移入回收站 \(moved) 张（\(ttlShortLabel)后自动删除）")
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("删除")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                .frame(minWidth: 50, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedIds.isEmpty || isBatchWorking)
        }
        .padding(.horizontal, 6)
        .frame(height: 58)
        .liquidGlassCapsule()
    }

    // MARK: - Floating Batch Action Dock (Trash)

    private var trashActionDock: some View {
        let allSelected = !downloads.trashItems.isEmpty && selectedTrashIds.count == downloads.trashItems.count
        return HStack(spacing: 2) {
            Button {
                Haptics.light()
                if allSelected {
                    selectedTrashIds.removeAll()
                } else {
                    selectedTrashIds = Set(downloads.trashItems.map { $0.id })
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                    Text(allSelected ? "全不选" : "全选")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(minWidth: 56, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())

            GlassDivider()

            Button {
                guard !selectedTrashIds.isEmpty else { return }
                let restored = downloads.restoreTrash(ids: selectedTrashIds)
                selectedTrashIds.removeAll()
                if downloads.trashItems.isEmpty { trashSelectMode = false }
                Haptics.success()
                showToast("已恢复 \(restored.count) 张图片到下载列表")
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("恢复")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                .frame(minWidth: 64, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)

            GlassDivider()

            Button {
                guard !selectedTrashIds.isEmpty else { return }
                let purged = downloads.permanentlyDeleteTrash(ids: selectedTrashIds)
                selectedTrashIds.removeAll()
                if downloads.trashItems.isEmpty { trashSelectMode = false }
                Haptics.light()
                showToast("已彻底删除 \(purged) 张本地图片")
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("彻底删除")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                .frame(minWidth: 66, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(selectedTrashIds.isEmpty)

            GlassDivider()

            Button {
                guard !downloads.trashItems.isEmpty else { return }
                Haptics.medium()
                showEmptyTrashAlert = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "trash.slash.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("清空")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundColor(.orange)
                .frame(minWidth: 56, minHeight: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(downloads.trashItems.isEmpty)
        }
        .padding(.horizontal, 6)
        .frame(height: 58)
        .liquidGlassCapsule()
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

// MARK: - 100% Offline Photo Viewer (Zoom, On-Device OCR, Rotate, Crop/Flip, Share, Save to Photos, Delete; Zero Server/GPU Dependencies!)

private struct LocalEditorSession: Identifiable {
    let id = UUID()
    let item: DownloadedPhoto
    let image: UIImage
}

struct DownloadedPhotoViewerView: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject var downloads: LocalDownloadsManager
    @ObservedObject private var uploadQueue = LocalImmichUploadQueue.shared
    let sourceFilter: String?
    let isTrashMode: Bool
    @Binding var currentIndex: Int
    let onClose: () -> Void
    let onOpenTrash: () -> Void

    @State private var loadedImage: UIImage?
    @State private var ambientImage: UIImage?
    @State private var visualRotation: Double = 0
    @State private var isBusy = false
    @State private var showHUD = true
    @State private var toastText: String?

    @State private var recognizedText = ""
    @State private var highlightLiveText = false
    @State private var showOCRTextSheet = false

    @State private var sharePayload: SharePayload?
    @State private var editorSession: LocalEditorSession?
    @State private var showUploadSettingsSheet = false

    private var displayedPhotos: [DownloadedPhoto] {
        if isTrashMode {
            return downloads.trashItems.map { $0.photo }
        }
        return downloads.items(filteredBy: sourceFilter)
    }

    private var currentItem: DownloadedPhoto? {
        let list = displayedPhotos
        guard currentIndex >= 0 && currentIndex < list.count else { return nil }
        return list[currentIndex]
    }

    private var currentTrashItem: DownloadedTrashItem? {
        guard isTrashMode, currentIndex >= 0 && currentIndex < downloads.trashItems.count else { return nil }
        return downloads.trashItems[currentIndex]
    }

    private var ttlShortLabel: String {
        let m = downloads.trashTTLMinutes
        if m >= 60 && m % 60 == 0 { return "\(m / 60)小时" }
        return "\(m)分钟"
    }

    var body: some View {
        ZStack {
            // Ambient blur backdrop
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

            // Native Zoom + On-Device VisionKit Live Text Canvas
            ZStack {
                ZoomablePhotoView(
                    image: loadedImage,
                    assetKey: currentItem.map { "\($0.id)|\($0.revision)" } ?? "",
                    visualRotation: visualRotation,
                    highlightLiveText: highlightLiveText,
                    onLiveTextAnalyzed: { text in
                        withAnimation(.easeInOut(duration: 0.2)) { recognizedText = text }
                    },
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) { showHUD.toggle() }
                    },
                    onSwipeLeft: {
                        if currentIndex < displayedPhotos.count - 1 {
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

                if loadedImage == nil {
                    ProgressView().tint(.white).scaleEffect(1.2)
                }
            }

            // Floating HUD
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
        .task(id: currentItem.map { "\($0.id)|\($0.revision)" } ?? "") {
            await loadCurrent()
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
                await applyEdited(sourceItem: session.item, data: data, saveAsNew: saveAsNew, isPNG: isPNG)
            }
        }
        .sheet(isPresented: $showUploadSettingsSheet) {
            DownloadsUploadSettingsSheet()
                .environmentObject(settings)
        }
        .onChange(of: uploadQueue.lastResultToken) { _ in
            if let msg = uploadQueue.lastResultMessage, !msg.isEmpty {
                showToast(msg)
            }
        }
        .onChange(of: displayedPhotos.count) { newCount in
            if newCount == 0 {
                onClose()
            } else if currentIndex >= newCount {
                currentIndex = newCount - 1
            }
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
                Text("\(min(currentIndex + 1, max(1, displayedPhotos.count))) / \(displayedPhotos.count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .fixedSize()
                Text("·").foregroundColor(.white.opacity(0.32))
                Text(currentItem?.displayName ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isTrashMode, let tItem = currentTrashItem {
                    TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                        Text(tItem.remainingBadge(at: ctx.date.timeIntervalSince1970))
                            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.68), in: Capsule())
                            .fixedSize()
                    }
                } else {
                    Text(currentItem?.uploadedToImmich == true ? "已入库" : (currentItem?.source ?? "离线"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(currentItem?.uploadedToImmich == true ? Color(red: 0.30, green: 0.90, blue: 0.45) : Color(red: 0.35, green: 0.78, blue: 1.0))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((currentItem?.uploadedToImmich == true ? Color.green : Color.blue).opacity(0.24), in: Capsule())
                        .fixedSize()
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
                Haptics.light()
                shareCurrent()
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())

            Menu {
                if !isTrashMode {
                    Button {
                        uploadCurrentDirectly()
                    } label: {
                        Label("直接上传到 Immich", systemImage: "icloud.and.arrow.up")
                    }

                    Button {
                        Haptics.light()
                        showUploadSettingsSheet = true
                    } label: {
                        let alb = settings.dlUploadAlbumName.isEmpty ? "仅入库" : settings.dlUploadAlbumName
                        Label("Immich 上传设置（\(alb)）", systemImage: "slider.horizontal.3")
                    }

                    Button {
                        Task { await openEditor() }
                    } label: {
                        Label("裁剪与翻转编辑", systemImage: "crop")
                    }

                    Button {
                        Haptics.light()
                        onOpenTrash()
                    } label: {
                        Label(downloads.trashItems.isEmpty ? "下载回收站" : "下载回收站 (\(downloads.trashItems.count))", systemImage: "clock.arrow.circlepath")
                    }
                }

                Button {
                    Task { await saveToSystemPhotos() }
                } label: {
                    Label("保存到系统相册", systemImage: "photo.badge.arrow.down")
                }

                if !recognizedText.isEmpty {
                    Divider()
                    Button {
                        Haptics.light()
                        highlightLiveText.toggle()
                    } label: {
                        Label(highlightLiveText ? "取消高亮文字" : "高亮图中可识别文字", systemImage: "text.viewfinder")
                    }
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

                if let it = currentItem {
                    Divider()
                    Button {
                        let res = it.resolutionText.map { " · \($0)" } ?? ""
                        showToast("来源：\(it.source) · \(it.formattedSize)\(res)")
                    } label: {
                        Label("来源：\(it.source) · \(it.formattedSize)", systemImage: "info.circle")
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

    // MARK: - Bottom Dock (Normal: Zero-Alert Delete | Rotate | Crop | Upload; Trash: Permanent Delete | Restore)

    @ViewBuilder
    private var bottomDock: some View {
        if isTrashMode {
            HStack(spacing: 6) {
                Button {
                    permanentlyDeleteCurrent()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("彻底删除")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .frame(minWidth: 128, minHeight: 50)
                    .background(Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.16), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.93))

                GlassDivider()

                Button {
                    restoreCurrent()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("恢复原图")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                    .frame(minWidth: 128, minHeight: 50)
                    .background(Color(red: 0.19, green: 0.82, blue: 0.35).opacity(0.16), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.93))
            }
            .padding(.horizontal, 8)
            .frame(height: 60)
            .liquidGlassCapsule()
        } else {
            HStack(spacing: 2) {
                Button {
                    softDeleteCurrent()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("删除")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .frame(minWidth: 74, minHeight: 50)
                    .background(Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.15), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))

                GlassDivider()

                Button {
                    Task { await rotateCurrent(degrees: -90) }
                } label: {
                    Image(systemName: "rotate.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 42, height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusy)

                Button {
                    Task { await rotateCurrent(degrees: 90) }
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 42, height: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusy)

                GlassDivider()

                Button {
                    Haptics.light()
                    Task { await openEditor() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "crop")
                            .font(.system(size: 15, weight: .semibold))
                        Text("裁剪")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(minWidth: 70, minHeight: 50)
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))
                .disabled(isBusy)

                GlassDivider()

                Button {
                    uploadCurrentDirectly()
                } label: {
                    let isCurUploading = currentItem.map { uploadQueue.uploadingIds.contains($0.id) } ?? false
                    HStack(spacing: 5) {
                        if isCurUploading {
                            ProgressView().tint(Color(red: 0.35, green: 0.85, blue: 1.0)).scaleEffect(0.75)
                        } else {
                            Image(systemName: currentItem?.uploadedToImmich == true ? "checkmark.icloud.fill" : "icloud.and.arrow.up")
                                .font(.system(size: 15.5, weight: .semibold))
                        }
                        Text(isCurUploading ? "上传中" : "入库")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundColor(currentItem?.uploadedToImmich == true ? Color(red: 0.30, green: 0.90, blue: 0.45) : Color(red: 0.35, green: 0.85, blue: 1.0))
                    .frame(minWidth: 74, minHeight: 50)
                    .background((currentItem?.uploadedToImmich == true ? Color.green : Color.blue).opacity(0.18), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))
                .disabled(isBusy)
            }
            .padding(.horizontal, 6)
            .frame(height: 60)
            .liquidGlassCapsule()
        }
    }

    // MARK: - Actions

    private func loadCurrent() async {
        guard let item = currentItem else { return }
        recognizedText = ""
        highlightLiveText = false
        visualRotation = 0

        // Pre-decode adjacent local photos (+1, +2, +3, -1) into RAM so swiping 15-20MB downloaded originals is 0ms instant!
        let list = displayedPhotos
        var neighbors: [DownloadedPhoto] = []
        for off in [1, 2, 3, -1] {
            let idx = currentIndex + off
            if idx >= 0 && idx < list.count {
                neighbors.append(list[idx])
            }
        }
        downloads.prefetchDisplayImages(for: neighbors)

        if let memHit = downloads.cachedDisplayImage(for: item) {
            loadedImage = memHit
            ambientImage = downloads.cachedThumb(for: item) ?? memHit
            return
        }
        if let thumb = downloads.cachedThumb(for: item) {
            ambientImage = thumb
        }
        if let img = await downloads.loadDisplayImage(for: item) {
            if !Task.isCancelled && currentItem?.id == item.id {
                loadedImage = img
                if ambientImage == nil { ambientImage = img }
            }
        }
    }

    private func uploadCurrentDirectly() {
        guard let item = currentItem else { return }
        let added = uploadQueue.enqueue(items: [item], settings: settings)
        Haptics.light()
        if added > 0 {
            let target = settings.dlUploadAlbumName.isEmpty ? "Immich" : "相册「\(settings.dlUploadAlbumName)」"
            showToast("正在后台上传到 \(target)…")
        } else {
            showToast("该图片正在上传中…")
        }
    }

    private func rotateCurrent(degrees: CGFloat) async {
        guard let item = currentItem, !isBusy else { return }
        Haptics.light()
        isBusy = true
        if let cur = loadedImage {
            let quick = await Task.detached(priority: .userInitiated) {
                cur.rotatedByDegrees(degrees)
            }.value
            loadedImage = quick
            ambientImage = quick
        }
        do {
            _ = try await downloads.rotatePhoto(id: item.id, degrees: degrees)
            Haptics.success()
            showToast("已本地无损旋转")
        } catch {
            showToast("旋转失败: \(error.localizedDescription)")
        }
        isBusy = false
    }

    private func openEditor() async {
        guard let item = currentItem, !isBusy else { return }
        isBusy = true
        // Wait briefly so iOS Menu dismissal never collides with fullScreenCover
        try? await Task.sleep(nanoseconds: 140_000_000)
        if let full = await downloads.loadLosslessUIImage(for: item) {
            isBusy = false
            if currentItem?.id == item.id {
                editorSession = LocalEditorSession(item: item, image: full)
            }
        } else {
            isBusy = false
            showToast("读取本地图片失败")
        }
    }

    private func applyEdited(sourceItem: DownloadedPhoto, data: Data, saveAsNew: Bool, isPNG: Bool) async {
        do {
            let result = try await downloads.saveEditedPhoto(sourceItem: sourceItem, data: data, isPNG: isPNG, saveAsNew: saveAsNew)
            if let newIdx = displayedPhotos.firstIndex(where: { $0.id == result.id }) {
                currentIndex = newIdx
            }
            if let img = UIImage(data: data) {
                loadedImage = img
                ambientImage = img
            }
            Haptics.success()
            showToast(saveAsNew ? "已另存为本地新图，已进入新图浏览" : "已替换本地原图")
        } catch {
            showToast("保存失败: \(error.localizedDescription)")
        }
    }

    private func shareCurrent() {
        guard let item = currentItem else { return }
        if isTrashMode {
            let url = downloads.fileURL(for: item)
            if FileManager.default.fileExists(atPath: url.path) {
                sharePayload = SharePayload(fileURLs: [url])
            }
            return
        }
        let urls = downloads.shareURLs(for: [item.id])
        if !urls.isEmpty {
            sharePayload = SharePayload(fileURLs: urls)
        }
    }

    private func saveToSystemPhotos() async {
        guard let item = currentItem else { return }
        do {
            _ = try await downloads.saveBatchToPhotos(ids: [item.id])
            Haptics.success()
            showToast("已保存到 iPhone 系统相册")
        } catch {
            showToast("保存失败: \(error.localizedDescription)")
        }
    }

    private func softDeleteCurrent() {
        guard let item = currentItem else { return }
        downloads.softDeletePhotos(ids: [item.id])
        Haptics.light()
        let rem = displayedPhotos
        if rem.isEmpty {
            onClose()
        } else {
            if currentIndex >= rem.count {
                currentIndex = rem.count - 1
            }
            showToast("已移入回收站（\(ttlShortLabel)后自动删除）")
        }
    }

    private func restoreCurrent() {
        guard let item = currentItem else { return }
        downloads.restoreTrash(ids: [item.id])
        Haptics.success()
        if downloads.trashItems.isEmpty {
            onClose()
        } else {
            if currentIndex >= downloads.trashItems.count {
                currentIndex = downloads.trashItems.count - 1
            }
            showToast("已恢复到下载列表最前")
        }
    }

    private func permanentlyDeleteCurrent() {
        guard let item = currentItem else { return }
        downloads.permanentlyDeleteTrash(ids: [item.id])
        Haptics.light()
        if downloads.trashItems.isEmpty {
            onClose()
        } else {
            if currentIndex >= downloads.trashItems.count {
                currentIndex = downloads.trashItems.count - 1
            }
            showToast("已彻底删除")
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

// MARK: - Downloads -> Immich Upload Preferences Sheet (Configured Separately So Upload Is 1-Tap Instant!)

struct DownloadsUploadSettingsSheet: View {
    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @State private var albums: [HubAlbumSummary] = []
    @State private var loadingAlbums = false
    @State private var albumSearch = ""

    private var filteredAlbums: [HubAlbumSummary] {
        let q = albumSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return albums }
        return albums.filter { $0.albumName.lowercased().contains(q) }
    }

    private var routeLabel: String {
        if settings.mode == .directImmich {
            return settings.directImmichURL.isEmpty ? "未配置直连" : "直连 Immich"
        }
        return settings.activeRoute.label
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("下载页一键上传 Immich 设置")
                                .font(.headline)
                            Text("在下载页点「入库」或「传Immich」将直接按此配置后台上传，不再弹窗打断 · 通道：\(routeLabel)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if settings.activeRoute == .offline && settings.mode == .hubServer {
                            Button("重连") {
                                Task {
                                    await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
                                    await loadAlbums()
                                }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                Section("默认行为") {
                    Toggle("上传时加为喜爱", isOn: $settings.dlUploadFavorite)
                    Toggle("上传成功后自动删除本地下载副本", isOn: $settings.dlDeleteAfterImmichUpload)
                }

                Section("默认目标相册（不选则仅入库）") {
                    Button {
                        Haptics.light()
                        settings.dlUploadAlbumName = ""
                    } label: {
                        HStack {
                            Label("仅入库 Immich（不加入相册）", systemImage: "tray.and.arrow.down")
                                .foregroundColor(.primary)
                            Spacer()
                            if settings.dlUploadAlbumName.isEmpty {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                                    .fontWeight(.semibold)
                            }
                        }
                    }

                    if loadingAlbums {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.8)
                            Text("正在读取 Immich 相册列表…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else if !albums.isEmpty {
                        if albums.count > 6 {
                            TextField("搜索相册名称…", text: $albumSearch)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        ForEach(filteredAlbums) { alb in
                            Button {
                                Haptics.light()
                                settings.dlUploadAlbumName = alb.albumName
                            } label: {
                                HStack {
                                    Text(alb.albumName)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    if let c = alb.assetCount {
                                        Text("(\(c))")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if settings.dlUploadAlbumName == alb.albumName {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                            .fontWeight(.semibold)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Immich 上传设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            if settings.mode == .hubServer && settings.normalizedBaseURL.isEmpty {
                await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
            }
            await loadAlbums()
        }
    }

    private func loadAlbums() async {
        guard !settings.normalizedBaseURL.isEmpty else { return }
        await MainActor.run { loadingAlbums = true }
        if let list = try? await HubAPI.shared.fetchImmichAlbums(settings: settings) {
            await MainActor.run {
                albums = list
                loadingAlbums = false
            }
        } else {
            await MainActor.run { loadingAlbums = false }
        }
    }
}

// MARK: - Pending VPS Favorite Downloads Queue Sheet

struct VPSPendingDownloadsSheet: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(settings.olActiveRoute == .lan ? "已连接局域网，自动下载并删网盘原图" : "当前未在局域网网盘模式")
                                .font(.subheadline.weight(.semibold))
                            Text(settings.olActiveRoute == .lan
                                 ? "下载到本地并校验完整后才会删除网盘原图；若中断或失败会自动续传重试。"
                                 : "切换为局域网模式后将自动开始下载，无需手动操作。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if vpsDownloads.items.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 36, weight: .light))
                                .foregroundColor(.green)
                            Text("全部 VPS 收藏已下载完成")
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Section("待下载队列 (\(vpsDownloads.items.count))") {
                        ForEach(vpsDownloads.items) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(item.status.label)
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(statusColor(item.status))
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
                                } label: {
                                    Label("移除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("VPS 收藏自动下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    if vpsDownloads.failedCount > 0 {
                        Button("清除失败") {
                            vpsDownloads.clearFailed()
                        }
                    }
                    if settings.olActiveRoute == .lan && !vpsDownloads.items.isEmpty {
                        Button("立即下载") {
                            vpsDownloads.retryAllNow(settings: settings)
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if settings.olActiveRoute == .lan {
                vpsDownloads.triggerIfLANReady(settings: settings, forceResetBackoff: false)
            }
        }
    }

    private func statusColor(_ status: PendingVPSDownloadStatus) -> Color {
        switch status {
        case .queued: return .cyan
        case .downloading: return .blue
        case .pendingDelete: return .green
        case .retryWait: return .orange
        case .failed: return .red
        }
    }
}
