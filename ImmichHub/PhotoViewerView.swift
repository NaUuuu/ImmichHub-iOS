import SwiftUI
import UIKit

private struct ImmichEditorSession: Identifiable {
    let id = UUID()
    let asset: AssetItem
    let image: UIImage
}

private struct ImmichMattingSession: Identifiable {
    let id = UUID()
    let asset: AssetItem
    let preview: UIImage?
}

private struct ImmichAssetCatSession: Identifiable {
    let id = UUID()
    let assetId: String
    let categories: [ClassifyCategoryItem]
    let initialSelected: [String]
}

struct PhotoViewerView: View {
    @Binding var items: [AssetItem]
    @Binding var currentIndex: Int
    let isTrashMode: Bool
    let trashCount: Int
    let onClose: () -> Void
    let onOpenTrash: () -> Void
    let onRefresh: () -> Void
    let onDelete: (AssetItem) -> Void
    let onRestore: (AssetItem) -> Void
    let onPermDelete: (AssetItem) -> Void
    let onAssetReplaced: (String, String) -> Void
    var onNeedMore: (() -> Void)? = nil

    @EnvironmentObject var settings: HubSettings

    @State private var loadedImage: UIImage?
    @State private var ambientImage: UIImage?
    @State private var loadFailed = false
    @State private var corruptReason: String?
    @State private var reloadNonce = 0
    @State private var isLoadingOriginal = false
    @State private var isShowingOriginal = false
    @State private var isBusyAction = false
    @State private var visualRotation: Double = 0
    @State private var toastText: String?
    @State private var showHUD = true

    // Live Text OCR state
    @State private var recognizedText: String = ""
    @State private var highlightLiveText = false
    @State private var showOCRTextSheet = false

    @State private var sharePayload: SharePayload?
    @State private var editorSession: ImmichEditorSession?
    @State private var mattingSession: ImmichMattingSession?
    @State private var pendingActionTask: Task<Void, Never>?
    @State private var showPermDeleteAlert = false
    @State private var assetCats: AssetClassifyInfo?
    @State private var catEditorSession: ImmichAssetCatSession?

    private var currentAsset: AssetItem? {
        guard currentIndex >= 0 && currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    private var isExternalDataSaver: Bool {
        settings.isExternalDataSaver
    }

    private var hasRecognizedText: Bool {
        !recognizedText.isEmpty
    }

    var body: some View {
        ZStack {
            // Layer 1: Full-screen edge-to-edge ambient blurred background (covers notch + bottom bar)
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

            // Layer 2: Native UIScrollView zoom/pan canvas with automatic Apple VisionKit Live Text OCR
            ZStack {
                ZoomablePhotoView(
                    image: loadedImage,
                    assetKey: currentAsset?.id ?? "",
                    visualRotation: visualRotation,
                    highlightLiveText: highlightLiveText,
                    onLiveTextAnalyzed: { text in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            recognizedText = text
                        }
                    },
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showHUD.toggle()
                        }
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
                        Text(currentAsset?.displayName ?? "")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.84))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                        if !isTrashMode, let a = currentAsset {
                            Button {
                                Haptics.medium()
                                onDelete(a)
                            } label: {
                                Label("立即删除此坏图", systemImage: "trash.fill")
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
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.25)
                } else if loadFailed && loadedImage == nil {
                    Button {
                        Haptics.light()
                        reloadNonce += 1
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                            Text("图片加载失败，轻点重试")
                                .font(.system(size: 14, weight: .semibold))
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

            // Layer 3: Floating iOS 27 Liquid Glass HUD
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
                    if settings.mode == .hubServer, let a = currentAsset {
                        viewerCategoryBar(assetId: a.id)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                            .transition(.opacity)
                    }
                    bottomDock
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .task(id: "\(currentAsset?.id ?? "")-\(isExternalDataSaver)-\(settings.wanQualityRaw)-\(reloadNonce)") {
            recognizedText = ""
            highlightLiveText = false
            loadFailed = false
            corruptReason = nil
            await loadCurrentImage()
        }
        .task(id: currentAsset?.id ?? "") {
            assetCats = nil
            if !isTrashMode && currentIndex >= max(0, items.count - 8) {
                onNeedMore?()
            }
            guard settings.mode == .hubServer, let aid = currentAsset?.id else { return }
            let currentSettings = settings
            // Fetch asset categories immediately on dedicated apiSession — never blocked by 4K image download!
            let assetInfoTask = Task<AssetClassifyInfo?, Never> {
                try? await HubAPI.shared.fetchAssetCategories(settings: currentSettings, assetId: aid)
            }
            if HubAPI.shared.cachedClassifyCategories.isEmpty {
                _ = try? await HubAPI.shared.fetchClassifyStatus(settings: currentSettings)
            }
            if let info = await assetInfoTask.value, !Task.isCancelled {
                await MainActor.run {
                    if currentAsset?.id == aid {
                        assetCats = info
                    }
                }
            }
        }
        .onChange(of: currentAsset?.id) { _ in
            cancelPendingAction()
        }
        .onDisappear {
            cancelPendingAction()
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: payload.fileURLs)
        }
        .sheet(isPresented: $showOCRTextSheet) {
            OCRTextSheet(text: recognizedText)
        }
        .sheet(item: $catEditorSession) { session in
            AssetCategoryEditorSheet(
                assetId: session.assetId,
                initialCategories: session.categories,
                initialSelected: session.initialSelected
            ) { updated in
                if currentAsset?.id == updated.asset_id {
                    assetCats = updated
                }
                showToast("已修正分类并锁定")
            }
            .environmentObject(settings)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $editorSession) { session in
            PhotoEditorSheet(sourceImage: session.image, assetName: session.asset.displayName) { editedData, saveAsNew, isPNG in
                await saveEditedImage(asset: session.asset, data: editedData, saveAsNew: saveAsNew, isPNG: isPNG)
            }
        }
        .fullScreenCover(item: $mattingSession) { session in
            let asset = session.asset
            PhotoMattingSheet(asset: asset, initialPreview: session.preview) { oldId, newId, filename, replaced in
                if replaced {
                    onAssetReplaced(oldId, newId)
                } else {
                    let stem = (asset.displayName as NSString).deletingPathExtension
                    let fname = (filename?.isEmpty == false) ? filename! : "\(stem.isEmpty ? newId : stem)_cutout.png"
                    let newItem = AssetItem(id: newId, name: fname, type: "IMAGE", trashedAt: nil, createdAt: nil)
                    let insertIdx = min(currentIndex + 1, items.count)
                    items.insert(newItem, at: insertIdx)
                    currentIndex = insertIdx
                }
                Task {
                    let kind = isExternalDataSaver ? "preview" : "original"
                    if let fresh = try? await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind) {
                        await MainActor.run {
                            loadedImage = fresh
                            isShowingOriginal = !isExternalDataSaver
                            showToast(replaced ? "去背 PNG 已替换原图" : "已存为新图，已进入新图浏览")
                        }
                    }
                }
            }
        }
        .alert("永久删除此图片？", isPresented: $showPermDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                if let a = currentAsset {
                    onPermDelete(a)
                }
            }
        } message: {
            Text("删除后将无法恢复。")
        }
    }

    // MARK: - Viewer Floating Category Strip & Quick Edit
    private func viewerCategoryBar(assetId: String) -> some View {
        let cats = assetCats?.categories ?? []
        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if cats.isEmpty {
                        Text("未分类")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.6))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .liquidGlassCapsule()
                    } else {
                        ForEach(cats) { c in
                            let tint: Color = (c.id == "rating:nsfw" || c.group == "nsfw")
                                ? Color.red.opacity(0.42)
                                : (c.id == "rating:suggestive" ? Color.orange.opacity(0.38) : .clear)
                            Text(c.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .liquidGlassCapsule(tint: tint)
                        }
                        if assetCats?.manual_lock == true {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.cyan)
                                .padding(.leading, 2)
                        }
                    }
                }
            }

            Button {
                Haptics.light()
                guard let aid = currentAsset?.id else { return }
                // Present sheet INSTANTLY (0ms) with cached categories & current selection via .sheet(item:) — zero stale capture!
                catEditorSession = ImmichAssetCatSession(
                    assetId: aid,
                    categories: HubAPI.shared.cachedClassifyCategories,
                    initialSelected: (assetCats?.categories ?? []).map { $0.id }
                )
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "tag")
                        .font(.system(size: 11, weight: .semibold))
                    Text("改分类")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .liquidGlassCapsule()
            }
            .buttonStyle(LiquidPressButtonStyle(scale: 0.94))
        }
    }

    // MARK: - iOS 27 Floating Top Bar (Clean with Native Menu for Crop / Trash / Save / OCR)
    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())

            // Center Counter, Name & Status Lens
            HStack(spacing: 6) {
                Text("\(min(currentIndex + 1, max(1, items.count))) / \(items.count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
                    .fixedSize()
                Text("·").foregroundColor(.white.opacity(0.32))
                Text(currentAsset?.displayName ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.76))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isExternalDataSaver {
                    if isShowingOriginal {
                        Text("原图")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.22), in: Capsule())
                            .fixedSize()
                    } else if isLoadingOriginal {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.62)
                    } else {
                        Button {
                            Haptics.light()
                            launchPhotoAction { await forceLoadOriginalOnExternal() }
                        } label: {
                            Text(settings.isHubExternalWAN ? settings.wanQuality.shortBadge : "省流")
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
                } else if isLoadingOriginal {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.62)
                } else if isShowingOriginal {
                    Text("原图")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.22), in: Capsule())
                        .fixedSize()
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .liquidGlassCapsule()

            // Live Text quick highlight pill (auto-appears whenever text is recognized in the photo!)
            if hasRecognizedText {
                Button {
                    Haptics.light()
                    highlightLiveText.toggle()
                    showToast(highlightLiveText ? "已高亮图中文字，长按文字即可选取复制" : "已取消文字高亮（仍可直接长按文字选取）")
                } label: {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(highlightLiveText ? Color(red: 1.0, green: 0.84, blue: 0.04) : .white)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .liquidGlassCircle(tint: highlightLiveText ? Color.yellow.opacity(0.24) : .clear)
                }
                .buttonStyle(LiquidPressButtonStyle())
                .transition(.scale.combined(with: .opacity))
            }

            // Quick Download Original to Offline Downloads Manager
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

            // Quick Share Original Circle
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

            // Native iOS Menu (Crop, Trash, Save Original, Copy All OCR Text)
            Menu {
                if !isTrashMode {
                    Button {
                        Haptics.light()
                        if settings.mode == .hubServer {
                            launchPhotoAction { await openMatting() }
                        } else {
                            showToast("AI 智能去背由电脑端 GPU 加速，请在设置中切换到「ImmichHub 服务」模式")
                        }
                    } label: {
                        Label("AI 智能去背 (透明 PNG)", systemImage: "wand.and.stars")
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
                        Label(trashCount > 0 ? "进入回收站 (\(trashCount))" : "进入回收站", systemImage: "clock.arrow.circlepath")
                    }
                }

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

                if hasRecognizedText {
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

                Divider()

                if isExternalDataSaver && !isShowingOriginal {
                    Button {
                        launchPhotoAction { await forceLoadOriginalOnExternal() }
                    } label: {
                        Label("手动加载无损原图", systemImage: "photo.badge.arrow.down")
                    }
                }

                Button {
                    if isExternalDataSaver && !isShowingOriginal {
                        let desc = settings.isHubExternalWAN ? settings.wanQuality.title : "1440p 预览"
                        showToast("外网极速省流：\(desc)，轻点顶部蓝标可按需加载原图")
                    } else if let img = loadedImage {
                        let w = Int(img.size.width * img.scale)
                        let h = Int(img.size.height * img.scale)
                        showToast("当前已加载无损原图 · \(w) × \(h)")
                    }
                } label: {
                    Label(isExternalDataSaver && !isShowingOriginal ? "外网模式：\(settings.isHubExternalWAN ? settings.wanQuality.title : "预览省流")" : "当前：无损原图", systemImage: isExternalDataSaver && !isShowingOriginal ? "leaf" : "sparkles")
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

    // MARK: - iOS 27 Floating Liquid Glass Bottom Dock (Generous Full-Area Hit Targets!)
    @ViewBuilder
    private var bottomDock: some View {
        if isTrashMode {
            HStack(spacing: 4) {
                Button {
                    Haptics.medium()
                    if let a = currentAsset { onRestore(a) }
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
                    Label("永久删除", systemImage: "trash.fill")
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
            // Spacious 4-button dock: Wide Delete | Rotate L & R | Wide Refresh
            // Every button has an explicit full-bounds .contentShape so taps NEVER miss!
            HStack(spacing: 4) {
                Button {
                    Haptics.medium()
                    if let a = currentAsset { onDelete(a) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 17, weight: .semibold))
                        Text("删除")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .frame(minWidth: 104, minHeight: 52)
                    .background(Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))

                GlassDivider()

                Button {
                    Task { await quickRotate(angle: 270) }
                } label: {
                    Image(systemName: "rotate.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 54, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusyAction)

                Button {
                    Task { await quickRotate(angle: 90) }
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 54, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusyAction)

                GlassDivider()

                Button {
                    Haptics.light()
                    onRefresh()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                        Text("刷新")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(minWidth: 96, minHeight: 52)
                    .contentShape(Capsule())
                }
                .buttonStyle(LiquidPressButtonStyle(scale: 0.92))
            }
            .padding(.horizontal, 6)
            .frame(height: 62)
            .liquidGlassCapsule()
        }
    }

    // MARK: - Progressive Zero-Stutter Image Loading (LAN 2-Stage + 4-Ahead Neighbor Prefetch; Zero-Waste WAN)
    private func prefetchNeighbors() {
        // Strictly NEVER prefetch on WAN: zero wasted data usage & 100% bandwidth reserved for current photo!
        guard !isExternalDataSaver else { return }
        for offset in 1...4 {
            let nextIdx = currentIndex + offset
            if nextIdx < items.count {
                let nextId = items[nextIdx].id
                if offset == 1 {
                    HubAPI.shared.prefetchImage(settings: settings, assetId: nextId, kind: "preview")
                }
                HubAPI.shared.prefetchImage(settings: settings, assetId: nextId, kind: "original")
            }
        }
        let prevIdx = currentIndex - 1
        if prevIdx >= 0 {
            let prevId = items[prevIdx].id
            HubAPI.shared.prefetchImage(settings: settings, assetId: prevId, kind: "original")
        }
    }

    private func loadCurrentImage() async {
        guard let asset = currentAsset else { return }
        visualRotation = 0

        // Feed tiny cached thumb into ambient blur layer so GPU never blurs a 20MB original.
        // On WAN, avoid making an extra network request just for ambient blur!
        let cachedThumb = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "thumb")
        if let t = cachedThumb {
            await MainActor.run { ambientImage = t }
        } else if !isExternalDataSaver {
            let s = settings
            let aid = asset.id
            Task.detached(priority: .utility) {
                if let t = try? await HubAPI.shared.fetchImage(settings: s, assetId: aid, kind: "thumb", highPriority: false) {
                    await MainActor.run {
                        if self.currentAsset?.id == aid {
                            self.ambientImage = t
                        }
                    }
                }
            }
        } else {
            await MainActor.run { ambientImage = nil }
        }

        if isExternalDataSaver {
            if let cachedPreview = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "preview") {
                await MainActor.run {
                    loadedImage = cachedPreview
                    if ambientImage == nil { ambientImage = cachedPreview }
                    isShowingOriginal = false
                    isLoadingOriginal = false
                    loadFailed = false
                }
                return
            }
            await MainActor.run {
                loadedImage = cachedThumb
                isShowingOriginal = false
                isLoadingOriginal = true
                loadFailed = false
            }
            do {
                let preview = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "preview", highPriority: true)
                if !Task.isCancelled {
                    await MainActor.run {
                        loadedImage = preview
                        if ambientImage == nil { ambientImage = preview }
                        isLoadingOriginal = false
                        loadFailed = false
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        isLoadingOriginal = false
                        if case HubAPIError.corruptImage(let reason) = error {
                            loadedImage = nil
                            ambientImage = nil
                            corruptReason = reason
                            loadFailed = false
                        } else if loadedImage == nil {
                            loadFailed = true
                        }
                    }
                }
            }
            return
        }

        // LAN mode: instant hit if already preloaded into memory cache!
        if let cachedOrig = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "original") {
            await MainActor.run {
                loadedImage = cachedOrig
                isShowingOriginal = true
                isLoadingOriginal = false
                loadFailed = false
                corruptReason = nil
            }
            prefetchNeighbors()
            return
        }

        // Progressive 2-stage LAN load: show cached preview/thumb immediately, fetch 1440p preview (~20ms) in parallel with off-thread 4K original!
        let cachedPreview = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "preview")
        await MainActor.run {
            loadedImage = cachedPreview ?? cachedThumb
            isShowingOriginal = false
            isLoadingOriginal = true
            loadFailed = false
            corruptReason = nil
        }

        // Start lightweight 1440p preview in parallel if not yet cached so 20MB+ photos become sharp in ~20ms!
        let previewTask: Task<Void, Never>? = (cachedPreview == nil) ? Task {
            if let prev = try? await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "preview", highPriority: true),
               !Task.isCancelled {
                await MainActor.run {
                    if self.currentAsset?.id == asset.id && !self.isShowingOriginal {
                        self.loadedImage = prev
                    }
                }
            }
        } : nil

        do {
            let orig = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "original", highPriority: true)
            previewTask?.cancel()
            if !Task.isCancelled {
                await MainActor.run {
                    loadedImage = orig
                    isShowingOriginal = true
                    isLoadingOriginal = false
                    loadFailed = false
                    corruptReason = nil
                }
                prefetchNeighbors()
            }
        } catch {
            previewTask?.cancel()
            if Task.isCancelled { return }
            if case HubAPIError.corruptImage(let reason) = error {
                await MainActor.run {
                    isLoadingOriginal = false
                    loadedImage = nil
                    ambientImage = nil
                    corruptReason = reason
                    loadFailed = false
                }
                return
            }
            do {
                let preview = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "preview", highPriority: true)
                if !Task.isCancelled {
                    await MainActor.run {
                        loadedImage = preview
                        isShowingOriginal = false
                        isLoadingOriginal = false
                        loadFailed = false
                    }
                    prefetchNeighbors()
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        isLoadingOriginal = false
                        if case HubAPIError.corruptImage(let reason) = error {
                            loadedImage = nil
                            ambientImage = nil
                            corruptReason = reason
                            loadFailed = false
                        } else if loadedImage == nil {
                            loadFailed = true
                        } else {
                            showToast("原图加载超时，已保持当前预览")
                        }
                    }
                }
            }
        }
    }

    private func cancelPendingAction() {
        pendingActionTask?.cancel()
        pendingActionTask = nil
        isBusyAction = false
    }

    private func launchPhotoAction(_ work: @escaping () async -> Void) {
        pendingActionTask?.cancel()
        pendingActionTask = Task { await work() }
    }

    private func isCancelledError(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        return false
    }

    private func forceLoadOriginalOnExternal() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        await MainActor.run {
            isLoadingOriginal = true
            showToast("正在加载无损原图…")
        }
        do {
            let orig = try await HubAPI.shared.fetchImage(settings: settings, assetId: targetId, kind: "original", highPriority: true)
            if !Task.isCancelled {
                await MainActor.run {
                    guard currentAsset?.id == targetId else { return }
                    loadedImage = orig
                    isShowingOriginal = true
                    isLoadingOriginal = false
                    let w = Int(orig.size.width * orig.scale)
                    let h = Int(orig.size.height * orig.scale)
                    showToast("已加载原图 · \(w) × \(h)")
                }
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isLoadingOriginal = false }
                return
            }
            await MainActor.run {
                guard currentAsset?.id == targetId else { return }
                isLoadingOriginal = false
                showToast("原图加载失败")
            }
        }
    }

    private func quickRotate(angle: Int) async {
        guard let asset = currentAsset, !isBusyAction else { return }
        Haptics.medium()
        isBusyAction = true
        visualRotation += (angle == 270 ? -90 : Double(angle))
        showToast("正在旋转 Immich 原图…")
        do {
            let newId = try await HubAPI.shared.rotateOriginal(settings: settings, assetId: asset.id, angle: angle)
            onAssetReplaced(asset.id, newId)
            let kind = isExternalDataSaver ? "preview" : "original"
            let fresh = try await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind)
            await MainActor.run {
                visualRotation = 0
                loadedImage = fresh
                isShowingOriginal = !isExternalDataSaver
                isBusyAction = false
                Haptics.success()
                showToast("已旋转并更新 Immich 原图")
            }
        } catch {
            await MainActor.run {
                visualRotation = 0
                isBusyAction = false
                showToast("旋转失败: \(error.localizedDescription)")
            }
        }
    }

    private func shareOriginal() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        Haptics.light()
        let cached = HubAPI.shared.hasCachedOriginalData(for: targetId)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在获取原图用于分享…") }
        }
        do {
            let (data, mime) = try await HubAPI.shared.fetchImageData(settings: settings, assetId: targetId, kind: "original")
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            let url = try OriginalFileHelper.writeTempFile(data: data, suggestedName: asset.displayName, mime: mime)
            await MainActor.run {
                isBusyAction = false
                guard currentAsset?.id == targetId else { return }
                sharePayload = SharePayload(fileURL: url)
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentAsset?.id == targetId {
                    showToast("获取原图失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func downloadOriginalLocally() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        Haptics.light()
        let cached = HubAPI.shared.hasCachedOriginalData(for: targetId)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在下载原图到本地…") }
        }
        do {
            let (data, mime) = try await HubAPI.shared.fetchImageData(settings: settings, assetId: targetId, kind: "original")
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            _ = try await LocalDownloadsManager.shared.saveDownload(
                data: data,
                suggestedName: asset.displayName,
                mime: mime,
                source: "Immich"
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
                if currentAsset?.id == targetId {
                    showToast("下载失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func saveOriginalToPhotos() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        Haptics.light()
        let cached = HubAPI.shared.hasCachedOriginalData(for: targetId)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在下载原图到相册…") }
        }
        do {
            let (data, _) = try await HubAPI.shared.fetchImageData(settings: settings, assetId: targetId, kind: "original")
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            try await OriginalFileHelper.saveToPhotos(data: data, filename: asset.displayName)
            await MainActor.run {
                isBusyAction = false
                Haptics.success()
                showToast("原图已保存到系统相册")
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentAsset?.id == targetId {
                    showToast("保存失败: \(error.localizedDescription)")
                }
            }
        }
    }

    private func openMatting() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        let previewSnap = loadedImage
        try? await Task.sleep(nanoseconds: 160_000_000)
        if Task.isCancelled { return }
        await MainActor.run {
            guard currentAsset?.id == targetId else { return }
            mattingSession = ImmichMattingSession(asset: asset, preview: previewSnap)
        }
    }

    private func openEditor() async {
        guard let asset = currentAsset else { return }
        let targetId = asset.id
        Haptics.light()
        let cached = HubAPI.shared.hasCachedOriginalData(for: targetId)
        await MainActor.run {
            isBusyAction = true
            if !cached { showToast("正在加载原图进入编辑…") }
        }
        try? await Task.sleep(nanoseconds: 160_000_000)
        if Task.isCancelled {
            await MainActor.run { isBusyAction = false }
            return
        }
        do {
            let img = try await HubAPI.shared.fetchRawOriginalImage(settings: settings, assetId: targetId)
            if Task.isCancelled {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                guard currentAsset?.id == targetId else { return }
                editorSession = ImmichEditorSession(asset: asset, image: img)
            }
        } catch {
            if isCancelledError(error) {
                await MainActor.run { isBusyAction = false }
                return
            }
            await MainActor.run {
                isBusyAction = false
                if currentAsset?.id == targetId {
                    showToast("原图加载失败")
                }
            }
        }
    }

    private func saveEditedImage(asset: AssetItem, data: Data, saveAsNew: Bool, isPNG: Bool) async {
        showToast(saveAsNew ? "正在存为新图到 Immich…" : "正在替换 Immich 原图…")
        do {
            let newId = try await HubAPI.shared.saveEditedOriginal(settings: settings, assetId: asset.id, imageData: data, isPNG: isPNG, saveAsNew: saveAsNew)
            let kind = isExternalDataSaver ? "preview" : "original"
            let fresh = try? await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind)
            await MainActor.run {
                if saveAsNew {
                    let stem = (asset.displayName as NSString).deletingPathExtension
                    let ext = isPNG ? "png" : "jpg"
                    let fname = "\(stem.isEmpty ? newId : stem)_edited.\(ext)"
                    let newItem = AssetItem(id: newId, name: fname, type: asset.type ?? "IMAGE", trashedAt: nil, createdAt: nil)
                    let insertIdx = min(currentIndex + 1, items.count)
                    items.insert(newItem, at: insertIdx)
                    currentIndex = insertIdx
                } else {
                    onAssetReplaced(asset.id, newId)
                }
                if let fresh = fresh {
                    loadedImage = fresh
                    isShowingOriginal = !isExternalDataSaver
                }
                Haptics.success()
                showToast(saveAsNew ? (isPNG ? "已存为透明 PNG 新图，已进入浏览" : "已存为新图，已进入新图浏览") : (isPNG ? "已替换原图（保留透明 PNG）" : "已替换 Immich 原图"))
            }
        } catch {
            await MainActor.run {
                showToast("保存失败: \(error.localizedDescription)")
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_300_000_000)
            await MainActor.run {
                if toastText == text {
                    withAnimation { toastText = nil }
                }
            }
        }
    }
}

/// Sheet allowing easy viewing, partial selection, or one-tap copying of all recognized text.
private struct OCRTextSheet: View {
    let text: String
    @Environment(\.dismiss) var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.body)
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            }
            .background(Color(white: 0.08).ignoresSafeArea())
            .navigationTitle("识别到的文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制 ✓" : "全部复制") {
                        UIPasteboard.general.string = text
                        Haptics.success()
                        copied = true
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
