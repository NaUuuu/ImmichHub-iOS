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

// MARK: - Unified Offline Downloads Space View (Batch Share / Batch Save / Batch Delete)

struct DownloadsSpaceView: View {
    @EnvironmentObject var settings: HubSettings
    @ObservedObject private var downloads = LocalDownloadsManager.shared
    @ObservedObject private var vpsDownloads = VPSFavoriteDownloadManager.shared
    let onOpenSettings: () -> Void

    @State private var selectMode = false
    @State private var selectedIds: Set<String> = []
    @State private var viewerOpen = false
    @State private var viewerIndex = 0
    @State private var sharePayload: SharePayload?
    @State private var showDeleteSelectedAlert = false
    @State private var showVPSQueueSheet = false
    @State private var uploadBatchItems: [DownloadedPhoto] = []
    @State private var showUploadSheet = false
    @State private var isBatchWorking = false
    @State private var toastMessage: String?

    private var gridColumns: [GridItem] {
        let count = max(2, min(4, settings.gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    var body: some View {
        ZStack {
            gridContent

            // Progressive Top Blur Shield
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
                .frame(height: 118)
                .allowsHitTesting(false)
                Spacer()
            }
            .ignoresSafeArea(edges: .top)

            // Floating HUD
            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)

                Spacer()

                if let msg = toastMessage {
                    Text(msg)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, (selectMode || !selectedIds.isEmpty) ? 10 : 76)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if selectMode || !selectedIds.isEmpty {
                    batchActionDock
                        .padding(.horizontal, 12)
                        .padding(.bottom, 74)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .fullScreenCover(isPresented: $viewerOpen) {
            DownloadedPhotoViewerView(
                downloads: downloads,
                currentIndex: $viewerIndex,
                onClose: { viewerOpen = false }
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
        .sheet(isPresented: $showUploadSheet) {
            DownloadsUploadToImmichSheet(
                items: uploadBatchItems,
                downloads: downloads
            ) { summary in
                selectedIds.removeAll()
                if downloads.items.isEmpty { selectMode = false }
                showToast(summary)
            }
            .environmentObject(settings)
        }
        .alert("删除所选本地图片？", isPresented: $showDeleteSelectedAlert) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) {
                let ids = selectedIds
                let count = ids.count
                downloads.deletePhotos(ids: ids)
                selectedIds.removeAll()
                if downloads.items.isEmpty {
                    selectMode = false
                }
                Haptics.success()
                showToast("已删除 \(count) 张本地图片")
            }
        } message: {
            Text("将从下载管理中永久删除选中的 \(selectedIds.count) 张本地图片（不影响服务器或网盘原图）。")
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                Text("下载")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                Text("\(downloads.items.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(.white.opacity(0.22), in: Capsule())
                if !downloads.items.isEmpty {
                    Text("·")
                        .foregroundColor(.white.opacity(0.35))
                    Text(downloads.formattedTotalSize)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .liquidGlassCapsule()

            Spacer(minLength: 4)

            if !downloads.items.isEmpty {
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

    // MARK: - Grid

    private var gridContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                vpsPendingBanner

                if downloads.items.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 44, weight: .light))
                            .foregroundColor(.white.opacity(0.35))
                        Text("暂无已下载的图片")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.72))
                        Text("在 Immich、网盘筛选或 AI 去背中点击「下载」，或在 VPS 模式下点击「收藏」并切回局域网，图片会保存在此处，支持离线编辑、批量分享删除及上传到 Immich")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.45))
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }
                    .padding(.top, vpsDownloads.items.isEmpty ? 100 : 48)
                    .padding(.horizontal, 34)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(Array(downloads.items.enumerated()), id: \.element.id) { idx, item in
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
                                    if item.uploadedToImmich == true {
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
            .padding(.top, 64)
            .padding(.bottom, selectMode ? 148 : 96)
        }
    }

    // MARK: - Floating Batch Action Dock

    private var batchActionDock: some View {
        HStack(spacing: 2) {
            Button {
                Haptics.light()
                if selectedIds.count == downloads.items.count {
                    selectedIds.removeAll()
                } else {
                    selectedIds = Set(downloads.items.map { $0.id })
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: selectedIds.count == downloads.items.count ? "checkmark.circle.fill" : "circle.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                    Text(selectedIds.count == downloads.items.count ? "全不选" : "全选")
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
                Haptics.light()
                let chosen = downloads.items.filter { selectedIds.contains($0.id) }
                guard !chosen.isEmpty else { return }
                uploadBatchItems = chosen
                showUploadSheet = true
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
                Haptics.medium()
                showDeleteSelectedAlert = true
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
    @Binding var currentIndex: Int
    let onClose: () -> Void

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
    @State private var showUploadSheet = false
    @State private var showDeleteAlert = false

    private var currentItem: DownloadedPhoto? {
        guard currentIndex >= 0 && currentIndex < downloads.items.count else { return nil }
        return downloads.items[currentIndex]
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
                        if currentIndex < downloads.items.count - 1 {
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
        .sheet(isPresented: $showUploadSheet) {
            if let cur = currentItem {
                DownloadsUploadToImmichSheet(
                    items: [cur],
                    downloads: downloads
                ) { summary in
                    if downloads.items.isEmpty {
                        onClose()
                    } else if currentIndex >= downloads.items.count {
                        currentIndex = downloads.items.count - 1
                    }
                    showToast(summary)
                }
                .environmentObject(settings)
            }
        }
        .alert("删除此本地图片？", isPresented: $showDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                deleteCurrent()
            }
        } message: {
            Text("仅从下载管理中删除该本地副本，不影响服务器或网盘原图。")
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
                Text("\(min(currentIndex + 1, max(1, downloads.items.count))) / \(downloads.items.count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .fixedSize()
                Text("·").foregroundColor(.white.opacity(0.32))
                Text(currentItem?.displayName ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(currentItem?.uploadedToImmich == true ? "已入库" : "离线")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(currentItem?.uploadedToImmich == true ? Color(red: 0.30, green: 0.90, blue: 0.45) : Color(red: 0.35, green: 0.78, blue: 1.0))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((currentItem?.uploadedToImmich == true ? Color.green : Color.blue).opacity(0.24), in: Capsule())
                    .fixedSize()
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
                Button {
                    Haptics.light()
                    showUploadSheet = true
                } label: {
                    Label("上传到 Immich", systemImage: "icloud.and.arrow.up")
                }

                Button {
                    Task { await openEditor() }
                } label: {
                    Label("裁剪与翻转编辑", systemImage: "crop")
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

    // MARK: - Bottom Dock (Delete | Rotate L/R | Crop | Upload to Immich)

    private var bottomDock: some View {
        HStack(spacing: 2) {
            Button {
                Haptics.medium()
                showDeleteAlert = true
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
                Haptics.light()
                showUploadSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 15.5, weight: .semibold))
                    Text("入库")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundColor(Color(red: 0.35, green: 0.85, blue: 1.0))
                .frame(minWidth: 74, minHeight: 50)
                .background(Color.blue.opacity(0.18), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(LiquidPressButtonStyle(scale: 0.92))
            .disabled(isBusy)
        }
        .padding(.horizontal, 6)
        .frame(height: 60)
        .liquidGlassCapsule()
    }

    // MARK: - Actions

    private func loadCurrent() async {
        guard let item = currentItem else { return }
        recognizedText = ""
        highlightLiveText = false
        visualRotation = 0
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
            if let newIdx = downloads.items.firstIndex(where: { $0.id == result.id }) {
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

    private func deleteCurrent() {
        guard let item = currentItem else { return }
        downloads.deletePhotos(ids: [item.id])
        Haptics.success()
        if downloads.items.isEmpty {
            onClose()
        } else if currentIndex >= downloads.items.count {
            currentIndex = downloads.items.count - 1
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

// MARK: - Upload Downloaded Photo(s) to Immich Sheet

struct DownloadsUploadToImmichSheet: View {
    let items: [DownloadedPhoto]
    @ObservedObject var downloads: LocalDownloadsManager
    let onFinished: (String) -> Void

    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @AppStorage("dlDeleteAfterImmichUpload") private var deleteAfterUpload = false
    @State private var selectedAlbumName = "" // "" = direct to Immich library (no album)
    @State private var markFavorite = false
    @State private var albums: [HubAlbumSummary] = []
    @State private var loadingAlbums = false
    @State private var albumSearch = ""

    @State private var isUploading = false
    @State private var uploadedCount = 0
    @State private var currentFileName = ""
    @State private var errorNotice: String?

    private var totalBytesFormatted: String {
        let sum = items.reduce(Int64(0)) { $0 + $1.fileSize }
        return ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }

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
                            Text("准备上传 \(items.count) 张图片到 Immich")
                                .font(.headline)
                            Text("总大小 \(totalBytesFormatted) · 当前通道：\(routeLabel)")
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

                    if isUploading {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: Double(uploadedCount), total: Double(max(1, items.count)))
                                .tint(Color(red: 0.35, green: 0.78, blue: 1.0))
                            Text("正在上传 \(uploadedCount + 1) / \(items.count)：\(currentFileName)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 4)
                    }

                    if let err = errorNotice {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                Section("上传选项") {
                    Toggle("上传时加为喜爱", isOn: $markFavorite)
                        .disabled(isUploading)
                    Toggle("上传成功后自动删除本地下载副本", isOn: $deleteAfterUpload)
                        .disabled(isUploading)
                }

                Section("目标相册（默认仅入库，不加入相册）") {
                    Button {
                        selectedAlbumName = ""
                    } label: {
                        HStack {
                            Label("仅入库 Immich（不加入相册）", systemImage: "tray.and.arrow.down")
                                .foregroundColor(.primary)
                            Spacer()
                            if selectedAlbumName.isEmpty {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                    .disabled(isUploading)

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
                                .disabled(isUploading)
                        }
                        ForEach(filteredAlbums) { alb in
                            Button {
                                selectedAlbumName = alb.albumName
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
                                    if selectedAlbumName == alb.albumName {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.blue)
                                            .fontWeight(.semibold)
                                    }
                                }
                            }
                            .disabled(isUploading)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("上传到 Immich")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isUploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isUploading ? "上传中…" : "开始上传") {
                        Task { await runUpload() }
                    }
                    .fontWeight(.bold)
                    .disabled(isUploading || items.isEmpty)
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

    private func runUpload() async {
        guard !isUploading else { return }
        await MainActor.run {
            isUploading = true
            uploadedCount = 0
            errorNotice = nil
        }

        if settings.mode == .hubServer && (settings.normalizedBaseURL.isEmpty || settings.activeRoute == .offline) {
            await NetworkRouteManager.shared.resolveBestRoute(settings: settings, force: true)
        }
        guard !settings.normalizedBaseURL.isEmpty else {
            await MainActor.run {
                isUploading = false
                errorNotice = "当前未连接到 ImmichHub 服务端（局域网或外网地址不可用）"
            }
            return
        }

        var succeededIds = Set<String>()
        var dupCount = 0
        var failCount = 0
        var firstErr = ""

        for item in items {
            await MainActor.run { currentFileName = item.displayName }
            do {
                let (data, mime) = try await downloads.readPhotoData(for: item)
                let (_, isDup) = try await HubAPI.shared.uploadLocalPhotoToImmich(
                    settings: settings,
                    data: data,
                    filename: item.displayName,
                    mime: mime,
                    albumName: selectedAlbumName,
                    favorite: markFavorite
                )
                succeededIds.insert(item.id)
                if isDup { dupCount += 1 }
            } catch {
                failCount += 1
                if firstErr.isEmpty { firstErr = error.localizedDescription }
            }
            await MainActor.run { uploadedCount += 1 }
        }

        await MainActor.run {
            isUploading = false
            if !succeededIds.isEmpty {
                if deleteAfterUpload {
                    downloads.deletePhotos(ids: succeededIds)
                } else {
                    downloads.markUploadedToImmich(ids: succeededIds)
                }
            }
            if failCount == 0 {
                Haptics.success()
                let targetText = selectedAlbumName.isEmpty ? "Immich" : "相册「\(selectedAlbumName)」"
                let dupNote = dupCount > 0 ? "（含 \(dupCount) 张已存在）" : ""
                let delNote = deleteAfterUpload ? "，已清理本地副本" : ""
                onFinished("已上传 \(succeededIds.count) 张到 \(targetText)\(dupNote)\(delNote)")
                dismiss()
            } else if !succeededIds.isEmpty {
                Haptics.warning()
                errorNotice = "成功 \(succeededIds.count) 张，失败 \(failCount) 张：\(firstErr)"
            } else {
                Haptics.warning()
                errorNotice = "上传失败：\(firstErr)"
            }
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
