import SwiftUI

struct PhotoViewerView: View {
    @Binding var items: [AssetItem]
    @Binding var currentIndex: Int
    let isTrashMode: Bool
    let onClose: () -> Void
    let onRefresh: () -> Void
    let onDelete: (AssetItem) -> Void
    let onRestore: (AssetItem) -> Void
    let onPermDelete: (AssetItem) -> Void
    let onAssetReplaced: (String, String) -> Void

    @EnvironmentObject var settings: HubSettings

    @State private var loadedImage: UIImage?
    @State private var isLoadingImage = false
    @State private var isShowingOriginal = false
    @State private var isBusyAction = false
    @State private var visualRotation: Double = 0
    @State private var toastText: String?
    @State private var showHUD = true

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0

    @State private var sharePayload: SharePayload?
    @State private var showEditor = false
    @State private var editorSourceImage: UIImage?
    @State private var showPermDeleteAlert = false

    private var currentAsset: AssetItem? {
        guard currentIndex >= 0 && currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    /// External mode strictly uses thumbnails for browsing to save data;
    /// full originals are ONLY fetched for explicit Edit, Download, or Share actions.
    private var isExternalDataSaver: Bool {
        settings.mode == .hubServer && settings.activeRoute == .external
    }

    var body: some View {
        GeometryReader { screen in
            let dismissProgress = min(1.0, max(0.0, dismissDragY / 260.0))
            ZStack {
                Color.black
                    .opacity(1.0 - dismissProgress * 0.45)
                    .ignoresSafeArea()

                // Strictly bounded Ambient Color-Bleed Background (NEVER expands ZStack width!)
                if let img = loadedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: screen.size.width, height: screen.size.height + screen.safeAreaInsets.top + screen.safeAreaInsets.bottom)
                        .clipped()
                        .blur(radius: 56)
                        .saturation(1.45)
                        .opacity(0.42 * (1.0 - dismissProgress))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Strictly screen-bounded foreground image (ZERO overflow on iPhone 14 Plus!)
                ZStack {
                    if let img = loadedImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: screen.size.width, maxHeight: screen.size.height)
                            .rotationEffect(.degrees(visualRotation))
                            .scaleEffect(scale * (1.0 - dismissProgress * 0.14))
                            .offset(x: offset.width, y: offset.height + dismissDragY)
                            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: visualRotation)
                    } else {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.2)
                    }
                }
                .frame(width: screen.size.width, height: screen.size.height)
                .clipped()
                .contentShape(Rectangle())
                .gesture(magnificationGesture)
                .simultaneousGesture(dragGesture(in: screen.size))
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        if scale > 1.05 {
                            resetZoom()
                        } else {
                            scale = 2.5
                            lastScale = 2.5
                        }
                    }
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showHUD.toggle()
                    }
                }

                // Floating iOS 27 Liquid Glass HUD Overlays (Strictly bounded to screen width)
                VStack(spacing: 0) {
                    if showHUD {
                        topBar
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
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
                .frame(width: screen.size.width, height: screen.size.height)
            }
            .frame(width: screen.size.width, height: screen.size.height)
            .clipped()
        }
        .task(id: "\(currentAsset?.id ?? "")-\(isShowingOriginal)-\(isExternalDataSaver)") {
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

    // MARK: - iOS 27 Floating Top Bar (Compact for 428pt iPhone 14 Plus)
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

            // Right Unified Action Capsule: [Original/Data-Saver | Share | Download]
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
                        isShowingOriginal = true
                        showToast("正在加载未压缩原图…")
                    } label: {
                        Text(isShowingOriginal ? "原图✓" : "原图")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(isShowingOriginal ? Color(red: 0.19, green: 0.82, blue: 0.35) : .white)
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
                HStack(spacing: 2) {
                    Button {
                        Haptics.medium()
                        if let a = currentAsset { onDelete(a) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.27, blue: 0.23))
                            .frame(width: 52, height: 48)
                    }
                    .buttonStyle(LiquidPressButtonStyle())

                    GlassDivider()

                    Button {
                        Task { await quickRotate(angle: 270) }
                    } label: {
                        Image(systemName: "rotate.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 50, height: 48)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                    .disabled(isBusyAction)

                    Button {
                        Task { await quickRotate(angle: 90) }
                    } label: {
                        Image(systemName: "rotate.right")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 50, height: 48)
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
                            .frame(width: 50, height: 48)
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
                            .frame(width: 52, height: 48)
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
                .padding(.horizontal, 8)
                .frame(height: 58)
                .liquidGlassCapsule()
            }
        }
    }

    // MARK: - Gestures
    private var magnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { val in
                scale = max(1.0, min(6.0, lastScale * val))
            }
            .onEnded { _ in
                if scale < 1.05 {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) { resetZoom() }
                } else {
                    lastScale = scale
                }
            }
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { val in
                if scale > 1.05 {
                    let maxX = (size.width * (scale - 1)) / 2
                    let maxY = (size.height * (scale - 1)) / 2
                    offset = CGSize(
                        width: max(-maxX, min(maxX, lastOffset.width + val.translation.width)),
                        height: max(-maxY, min(maxY, lastOffset.height + val.translation.height))
                    )
                } else if val.translation.height > 18 && abs(val.translation.height) > abs(val.translation.width) * 1.35 {
                    dismissDragY = val.translation.height * 0.72
                }
            }
            .onEnded { val in
                if scale > 1.05 {
                    lastOffset = offset
                    return
                }
                if val.translation.height > 110 && abs(val.translation.height) > abs(val.translation.width) * 1.25 {
                    onClose()
                    return
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) { dismissDragY = 0 }

                if abs(val.translation.width) > 46 && abs(val.translation.width) > abs(val.translation.height) * 1.2 {
                    if val.translation.width < 0 && currentIndex < items.count - 1 {
                        Haptics.light()
                        resetZoom()
                        isShowingOriginal = false
                        currentIndex += 1
                    } else if val.translation.width > 0 && currentIndex > 0 {
                        Haptics.light()
                        resetZoom()
                        isShowingOriginal = false
                        currentIndex -= 1
                    }
                }
            }
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
        dismissDragY = 0
    }

    // MARK: - Image Loading & Actions
    private func browseImageKind() -> String {
        if isExternalDataSaver {
            // External mode NEVER fetches original or heavy preview while browsing!
            return "thumb"
        }
        return isShowingOriginal ? "original" : "preview"
    }

    private func loadCurrentImage() async {
        guard let asset = currentAsset else { return }
        if isExternalDataSaver && isShowingOriginal {
            isShowingOriginal = false
        }
        isLoadingImage = true
        visualRotation = 0
        do {
            let kind = browseImageKind()
            let img = try await HubAPI.shared.fetchImage(settings: settings, assetId: asset.id, kind: kind)
            await MainActor.run {
                self.loadedImage = img
                self.isLoadingImage = false
            }
        } catch {
            await MainActor.run {
                self.isLoadingImage = false
                showToast("图片加载失败")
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
            let kind = browseImageKind()
            let fresh = try await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind)
            await MainActor.run {
                visualRotation = 0
                loadedImage = fresh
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
            let kind = browseImageKind()
            let fresh = try await HubAPI.shared.fetchImage(settings: settings, assetId: newId, kind: kind)
            await MainActor.run {
                loadedImage = fresh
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

// MARK: - Native Crop / Flip / Rotate Editor Sheet
struct PhotoEditorSheet: View {
    let sourceImage: UIImage
    let assetName: String
    let onSave: (Data) async -> Void

    @Environment(\.dismiss) var dismiss
    @State private var rotationSteps: Int = 0
    @State private var flipH = false
    @State private var flipV = false
    @State private var cropInsetX: CGFloat = 0
    @State private var cropInsetY: CGFloat = 0
    @State private var saving = false

    private var previewImage: UIImage {
        renderTransformed(includeCrop: false)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 16) {
                    GeometryReader { geo in
                        ZStack {
                            Image(uiImage: previewImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: geo.size.width, maxHeight: geo.size.height)
                                .overlay {
                                    GeometryReader { imgGeo in
                                        let w = imgGeo.size.width * (1 - cropInsetX * 2)
                                        let h = imgGeo.size.height * (1 - cropInsetY * 2)
                                        Rectangle()
                                            .stroke(.white, lineWidth: 1.5)
                                            .frame(width: max(20, w), height: max(20, h))
                                            .position(x: imgGeo.size.width / 2, y: imgGeo.size.height / 2)
                                    }
                                }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    }
                    .padding(.horizontal, 12)

                    VStack(spacing: 10) {
                        HStack {
                            Text("左右裁边").font(.caption).foregroundColor(.secondary).frame(width: 56, alignment: .leading)
                            Slider(value: $cropInsetX, in: 0...0.4)
                        }
                        HStack {
                            Text("上下裁边").font(.caption).foregroundColor(.secondary).frame(width: 56, alignment: .leading)
                            Slider(value: $cropInsetY, in: 0...0.4)
                        }
                        HStack(spacing: 8) {
                            Button("↺ 左旋") { rotationSteps = (rotationSteps + 3) % 4 }
                            Button("↻ 右旋") { rotationSteps = (rotationSteps + 1) % 4 }
                            Button("⇄ 水平") { flipH.toggle() }
                            Button("⇅ 垂直") { flipV.toggle() }
                            Button("重置") {
                                rotationSteps = 0; flipH = false; flipV = false
                                cropInsetX = 0; cropInsetY = 0
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                    .padding()
                    .liquidGlassRounded(22)
                    .padding(.horizontal)
                }
            }
            .navigationTitle("裁剪编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        saving = true
                        Task {
                            let finalImg = renderTransformed(includeCrop: true)
                            if let data = finalImg.jpegData(compressionQuality: 0.95) {
                                await onSave(data)
                            }
                            await MainActor.run {
                                saving = false
                                dismiss()
                            }
                        }
                    }
                    .disabled(saving)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func renderTransformed(includeCrop: Bool) -> UIImage {
        var img = sourceImage.normalizedOrientation()
        if rotationSteps != 0 {
            img = img.rotatedByDegrees(CGFloat(rotationSteps * 90))
        }
        if flipH || flipV {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let r = UIGraphicsImageRenderer(size: img.size, format: format)
            img = r.image { ctx in
                let cg = ctx.cgContext
                cg.translateBy(x: img.size.width / 2, y: img.size.height / 2)
                cg.scaleBy(x: flipH ? -1 : 1, y: flipV ? -1 : 1)
                img.draw(in: CGRect(x: -img.size.width / 2, y: -img.size.height / 2, width: img.size.width, height: img.size.height))
            }
        }
        if includeCrop && (cropInsetX > 0.001 || cropInsetY > 0.001), let cgImg = img.cgImage {
            let w = CGFloat(cgImg.width)
            let h = CGFloat(cgImg.height)
            let rect = CGRect(
                x: w * cropInsetX,
                y: h * cropInsetY,
                width: max(1, w * (1 - cropInsetX * 2)),
                height: max(1, h * (1 - cropInsetY * 2))
            ).integral
            if let cropped = cgImg.cropping(to: rect) {
                return UIImage(cgImage: cropped, scale: 1, orientation: .up)
            }
        }
        return img
    }
}
