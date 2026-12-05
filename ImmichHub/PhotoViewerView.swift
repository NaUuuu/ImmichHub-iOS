import SwiftUI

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

    @EnvironmentObject var settings: HubSettings

    @State private var loadedImage: UIImage?
    @State private var isLoadingOriginal = false
    @State private var isShowingOriginal = false
    @State private var isBusyAction = false
    @State private var visualRotation: Double = 0
    @State private var toastText: String?
    @State private var showHUD = true

    @State private var sharePayload: SharePayload?
    @State private var showEditor = false
    @State private var editorSourceImage: UIImage?
    @State private var showPermDeleteAlert = false

    private var currentAsset: AssetItem? {
        guard currentIndex >= 0 && currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    /// External mode strictly uses thumbnails for browsing to save data;
    /// LAN mode automatically loads full Originals;
    /// Edit, Download, and Share ALWAYS use full Originals in all modes.
    private var isExternalDataSaver: Bool {
        settings.mode == .hubServer && settings.activeRoute == .external
    }

    var body: some View {
        ZStack {
            // Layer 1: True full-screen edge-to-edge ambient blurred background
            // Covers notch area AND bottom home-indicator area 100% with overscan so zero black bars appear!
            GeometryReader { full in
                ZStack {
                    Color.black
                    if let img = loadedImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: full.size.width * 1.24, height: full.size.height * 1.24)
                            .position(x: full.size.width * 0.5, y: full.size.height * 0.5)
                            .blur(radius: 52)
                            .saturation(1.45)
                            .opacity(0.62)
                    }
                    // Subtle neutral vignette so white Liquid Glass stays crisp on very bright photos
                    Color.black.opacity(0.24)
                }
                .frame(width: full.size.width, height: full.size.height)
                .clipped()
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Layer 2: Native UIScrollView photo canvas (edge-to-edge, simultaneous 2-finger pinch + pan, 1-finger pan)
            ZStack {
                ZoomablePhotoView(
                    image: loadedImage,
                    assetKey: currentAsset?.id ?? "",
                    visualRotation: visualRotation,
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

                if loadedImage == nil {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.25)
                }
            }

            // Layer 3: Floating iOS 27 Liquid Glass HUD (automatically respects iPhone 14 Plus notch & bottom safe area)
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
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .task(id: "\(currentAsset?.id ?? "")-\(isExternalDataSaver)") {
            await loadCurrentImage()
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: [payload.fileURL])
        }
        .fullScreenCover(isPresented: $showEditor) {
            if let img = editorSourceImage, let asset = currentAsset {
                PhotoEditorSheet(sourceImage: img, assetName: asset.displayName) { editedData in
                    await saveEditedImage(asset: asset, data: editedData)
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

    // MARK: - iOS 27 Floating Top Bar
    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())

            // Center Counter & Name Lens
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
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .frame(maxWidth: .infinity)
            .liquidGlassCapsule()

            // Right Unified Action Capsule: [Original/Data-Saver Status | Share | Download]
            HStack(spacing: 2) {
                if isExternalDataSaver {
                    Button {
                        Haptics.light()
                        showToast("外网省流模式：浏览仅加载缩略图，编辑/下载/分享仍为原图")
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 11))
                            Text("省流")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(Color(red: 0.35, green: 0.78, blue: 1.0))
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                } else {
                    Button {
                        Haptics.light()
                        if isShowingOriginal, let img = loadedImage {
                            let w = Int(img.size.width * img.scale)
                            let h = Int(img.size.height * img.scale)
                            showToast("局域网已自动加载原图 · \(w) × \(h)")
                        } else {
                            showToast("正在加载原图…")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isLoadingOriginal {
                                ProgressView().tint(.white).scaleEffect(0.65)
                            }
                            Text(isShowingOriginal ? "原图" : "加载")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(isShowingOriginal ? Color(red: 0.19, green: 0.82, blue: 0.35) : .white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }

                GlassDivider(height: 18)

                Button {
                    Task { await shareOriginal() }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusyAction)

                GlassDivider(height: 18)

                Button {
                    Task { await saveOriginalToPhotos() }
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(isBusyAction)
            }
            .padding(.horizontal, 4)
            .frame(height: 42)
            .liquidGlassCapsule()
            .fixedSize()
        }
    }

    // MARK: - iOS 27 Floating Liquid Glass Bottom Dock
    private var bottomDock: some View {
        Group {
            if isTrashMode {
                HStack(spacing: 4) {
                    Button {
                        Haptics.medium()
                        if let a = currentAsset { onRestore(a) }
                    } label: {
                        Label("恢复此图", systemImage: "arrow.uturn.backward.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Color(red: 0.19, green: 0.82, blue: 0.35))
                            .padding(.horizontal, 20)
                            .frame(height: 48)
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
                            .padding(.horizontal, 20)
                            .frame(height: 48)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
                .padding(.horizontal, 8)
                .frame(height: 58)
                .liquidGlassCapsule()
            } else {
                HStack(spacing: 10) {
                    HStack(spacing: 2) {
                        Button {
                            Haptics.medium()
                            if let a = currentAsset { onDelete(a) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(LiquidPressButtonStyle())

                        GlassDivider()

                        Button {
                            Task { await quickRotate(angle: 270) }
                        } label: {
                            Image(systemName: "rotate.left")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 46, height: 48)
                        }
                        .buttonStyle(LiquidPressButtonStyle())
                        .disabled(isBusyAction)

                        Button {
                            Task { await quickRotate(angle: 90) }
                        } label: {
                            Image(systemName: "rotate.right")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 46, height: 48)
                        }
                        .buttonStyle(LiquidPressButtonStyle())
                        .disabled(isBusyAction)

                        GlassDivider()

                        Button {
                            Task { await openEditor() }
                        } label: {
                            Image(systemName: "crop")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 46, height: 48)
                        }
                        .buttonStyle(LiquidPressButtonStyle())
                        .disabled(isBusyAction)

                        GlassDivider()

                        Button {
                            Haptics.light()
                            onRefresh()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 48, height: 48)
                        }
                        .buttonStyle(LiquidPressButtonStyle())
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 58)
                    .liquidGlassCapsule()

                    // Detached iOS 27 Liquid Glass lens to jump straight into Recently Deleted (Trash)
                    Button {
                        Haptics.light()
                        onOpenTrash()
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 58, height: 58)
                                .liquidGlassCircle()

                            if trashCount > 0 {
                                Text(trashCount > 99 ? "99+" : "\(trashCount)")
                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color(red: 1.0, green: 0.27, blue: 0.23), in: Capsule())
                                    .offset(x: 2, y: -2)
                            }
                        }
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                    .accessibilityLabel("进入回收站")
                }
            }
        }
    }

    // MARK: - Image Loading (LAN Auto-Original / External Thumbnail Data-Saver)
    private func loadCurrentImage() async {
        guard let asset = currentAsset else { return }
        visualRotation = 0

        if isExternalDataSaver {
            // External mode: strictly load thumbnail ONLY while browsing
            await MainActor.run {
                isShowingOriginal = false
                isLoadingOriginal = false
                loadedImage = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "thumb")
            }
            do {
                let thumb = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "thumb")
                if !Task.isCancelled {
                    await MainActor.run { loadedImage = thumb }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { showToast("缩略图加载失败") }
                }
            }
            return
        }

        // LAN mode: show cached original immediately, or show cached thumb as zero-flash placeholder while auto-fetching original!
        if let cachedOrig = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "original") {
            await MainActor.run {
                loadedImage = cachedOrig
                isShowingOriginal = true
                isLoadingOriginal = false
            }
            return
        }

        let placeholder = HubAPI.shared.cachedImage(settings: settings, assetId: asset.id, kind: "thumb")
        await MainActor.run {
            loadedImage = placeholder
            isShowingOriginal = false
            isLoadingOriginal = true
        }

        do {
            let orig = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "original")
            if !Task.isCancelled {
                await MainActor.run {
                    loadedImage = orig
                    isShowingOriginal = true
                    isLoadingOriginal = false
                }
            }
        } catch {
            // Fallback to preview if original fails (e.g. unsupported RAW format)
            if let preview = try? await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "preview"), !Task.isCancelled {
                await MainActor.run {
                    loadedImage = preview
                    isShowingOriginal = false
                    isLoadingOriginal = false
                }
            } else if !Task.isCancelled {
                await MainActor.run {
                    isLoadingOriginal = false
                    showToast("原图加载失败")
                }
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
            let kind = isExternalDataSaver ? "thumb" : "original"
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

    /// Always fetches full Original for Sharing (even in External Data-Saver mode).
    private func shareOriginal() async {
        guard let asset = currentAsset, !isBusyAction else { return }
        Haptics.light()
        isBusyAction = true
        showToast("正在获取原图用于分享…")
        do {
            let (data, mime) = try await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "original")
            let url = try OriginalFileHelper.writeTempFile(data: data, suggestedName: asset.displayName, mime: mime)
            await MainActor.run {
                isBusyAction = false
                sharePayload = SharePayload(fileURL: url)
            }
        } catch {
            await MainActor.run {
                isBusyAction = false
                showToast("获取原图失败: \(error.localizedDescription)")
            }
        }
    }

    /// Always fetches full Original for Downloading to Photos (even in External Data-Saver mode).
    private func saveOriginalToPhotos() async {
        guard let asset = currentAsset, !isBusyAction else { return }
        Haptics.light()
        isBusyAction = true
        showToast("正在下载原图到相册…")
        do {
            let (data, _) = try await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "original")
            try await OriginalFileHelper.saveToPhotos(data: data, filename: asset.displayName)
            await MainActor.run {
                isBusyAction = false
                Haptics.success()
                showToast("原图已保存到系统相册")
            }
        } catch {
            await MainActor.run {
                isBusyAction = false
                showToast("保存失败: \(error.localizedDescription)")
            }
        }
    }

    /// Always fetches full Original for Editing (even in External Data-Saver mode).
    private func openEditor() async {
        guard let asset = currentAsset, !isBusyAction else { return }
        Haptics.light()
        isBusyAction = true
        showToast("正在加载原图进入编辑…")
        do {
            let img = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: "original")
            await MainActor.run {
                isBusyAction = false
                editorSourceImage = img
                showEditor = true
            }
        } catch {
            await MainActor.run {
                isBusyAction = false
                showToast("原图加载失败")
            }
        }
    }

    private func saveEditedImage(asset: AssetItem, data: Data) async {
        showToast("正在替换 Immich 原图…")
        do {
            let newId = try await HubAPI.shared.saveEditedOriginal(settings: settings, assetId: asset.id, imageData: data)
            onAssetReplaced(asset.id, newId)
            let kind = isExternalDataSaver ? "thumb" : "original"
            let fresh = try await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind)
            await MainActor.run {
                loadedImage = fresh
                isShowingOriginal = !isExternalDataSaver
                Haptics.success()
                showToast("已替换 Immich 原图")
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
