import SwiftUI
import UIKit
import CoreImage

// MARK: - Matting API Models

struct MattingTimings: Codable {
    let birefnet: Double?
    let total: Double?
    let provider: String?
}

struct MattingInitResponse: Codable {
    let ok: Bool?
    let session_id: String
    let orig_w: Int
    let orig_h: Int
    let work_w: Int
    let work_h: Int
    let can_undo: Bool?
    let can_redo: Bool?
    let timings_ms: MattingTimings?
    let mask_png_b64: String
}

struct MattingStepResponse: Codable {
    let ok: Bool?
    let can_undo: Bool?
    let can_redo: Bool?
    let elapsed_ms: Double?
    let mask_png_b64: String
}

struct MattingSaveResponse: Codable {
    let ok: Bool?
    let new_id: String?
    let filename: String?
}

// MARK: - Tool & Backdrop Enums

private enum MattingToolMode: String, CaseIterable, Identifiable {
    case smartAdd = "smart_add"
    case smartRemove = "smart_remove"
    case manualAdd = "manual_add"
    case manualRemove = "manual_remove"
    case pan = "pan"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartAdd: return "智能留"
        case .smartRemove: return "智能去"
        case .manualAdd: return "手动留"
        case .manualRemove: return "手动擦"
        case .pan: return "拖动"
        }
    }

    var icon: String {
        switch self {
        case .smartAdd: return "sparkles"
        case .smartRemove: return "scissors"
        case .manualAdd: return "paintbrush.pointed"
        case .manualRemove: return "eraser"
        case .pan: return "hand.draw"
        }
    }

    var tint: Color {
        switch self {
        case .smartAdd, .manualAdd:
            return Color(red: 0.19, green: 0.82, blue: 0.35)
        case .smartRemove, .manualRemove:
            return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .pan:
            return Color(red: 0.36, green: 0.65, blue: 1.0)
        }
    }

    var isManual: Bool {
        self == .manualAdd || self == .manualRemove
    }

    var isBrush: Bool {
        self != .pan
    }
}

private struct MattingColorPreset: Identifiable, Equatable {
    let id: String
    let title: String
    let hex: String // "" means transparent checkerboard
    let color: Color

    static let all: [MattingColorPreset] = [
        .init(id: "transparent", title: "透明", hex: "", color: .clear),
        .init(id: "white", title: "纯白", hex: "#ffffff", color: .white),
        .init(id: "black", title: "纯黑", hex: "#000000", color: .black),
        .init(id: "lgray", title: "浅灰", hex: "#e5e7eb", color: Color(red: 0.90, green: 0.91, blue: 0.92)),
        .init(id: "dgray", title: "深灰", hex: "#262933", color: Color(red: 0.15, green: 0.16, blue: 0.20)),
        .init(id: "idblue", title: "证件蓝", hex: "#438edb", color: Color(red: 0.26, green: 0.56, blue: 0.86)),
        .init(id: "idred", title: "证件红", hex: "#d9363e", color: Color(red: 0.85, green: 0.21, blue: 0.24)),
        .init(id: "cream", title: "暖米白", hex: "#f5efe6", color: Color(red: 0.96, green: 0.94, blue: 0.90)),
        .init(id: "sage", title: "莫兰迪绿", hex: "#d7e5df", color: Color(red: 0.84, green: 0.90, blue: 0.87)),
        .init(id: "sakura", title: "樱花粉", hex: "#fde2e8", color: Color(red: 0.99, green: 0.89, blue: 0.91))
    ]
}

private func colorToHex(_ color: Color) -> String {
    let ui = UIColor(color)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    ui.getRed(&r, green: &g, blue: &b, alpha: &a)
    return String(format: "#%02x%02x%02x", Int(round(max(0, min(1, r)) * 255)), Int(round(max(0, min(1, g)) * 255)), Int(round(max(0, min(1, b)) * 255)))
}

// MARK: - Hardware-Accelerated CoreImage Mask Compositor

private enum MattingCompositor {
    static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func composite(source: UIImage, maskBase64: String) -> UIImage? {
        guard let maskData = Data(base64Encoded: maskBase64),
              let maskUI = UIImage(data: maskData),
              let srcCG = source.cgImage,
              let maskCG = maskUI.cgImage else {
            return nil
        }

        let srcCI = CIImage(cgImage: srcCG)
        let rawMaskCI = CIImage(cgImage: maskCG)
        let sx = srcCI.extent.width / max(1, rawMaskCI.extent.width)
        let sy = srcCI.extent.height / max(1, rawMaskCI.extent.height)
        let scaledMaskCI = rawMaskCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let clearBG = CIImage(color: .clear).cropped(to: srcCI.extent)

        guard let filter = CIFilter(name: "CIBlendWithMask") else { return nil }
        filter.setValue(srcCI, forKey: kCIInputImageKey)
        filter.setValue(clearBG, forKey: kCIInputBackgroundImageKey)
        filter.setValue(scaledMaskCI, forKey: kCIInputMaskImageKey)

        guard let outCI = filter.outputImage,
              let outCG = ciContext.createCGImage(outCI, from: srcCI.extent) else {
            return nil
        }
        return UIImage(cgImage: outCG, scale: 1.0, orientation: .up)
    }
}

// MARK: - Checkerboard Pattern View

private struct CheckerboardView: View {
    let squareSize: CGFloat = 12

    var body: some View {
        Canvas { ctx, size in
            let light = Color(white: 0.24)
            let dark = Color(white: 0.16)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(dark))
            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            for r in 0..<rows {
                for c in 0..<cols where (r + c).isMultiple(of: 2) {
                    let rect = CGRect(
                        x: CGFloat(c) * squareSize,
                        y: CGFloat(r) * squareSize,
                        width: squareSize,
                        height: squareSize
                    )
                    ctx.fill(Path(rect), with: .color(light))
                }
            }
        }
    }
}

// MARK: - Native iOS 27 Liquid Glass Smart-Brush Matting Sheet

struct PhotoMattingSheet: View {
    let asset: AssetItem
    let initialPreview: UIImage?
    var onAssetReplaced: ((String, String) -> Void)? = nil

    @EnvironmentObject var settings: HubSettings
    @Environment(\.dismiss) private var dismiss

    @State private var baseImage: UIImage?
    @State private var cutoutImage: UIImage?
    @State private var sessionId: String?
    @State private var origSizeText: String = ""

    @State private var isInitializing = true
    @State private var isBusy = false
    @State private var statusText: String = "正在唤醒 PC GPU 自动去背…"
    @State private var toastText: String?

    @State private var toolMode: MattingToolMode = .smartAdd
    @State private var selectedBgHex: String = "" // "" = transparent checkerboard
    @State private var customColor: Color = Color(red: 0.26, green: 0.56, blue: 0.86)
    @State private var isCustomBg = false
    @State private var applyBgOnExport = true
    @State private var manualRadius: Double = 0.024
    @State private var showOriginal = false
    @State private var canUndo = false
    @State private var canRedo = false
    @State private var showReplaceConfirm = false

    // Interactive drawing & zoom/pan state
    @State private var liveStrokePoints: [CGPoint] = [] // normalized [0...1]
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero

    @State private var sharePayload: SharePayload?

    private var exportFilename: String {
        let stem = (asset.displayName as NSString).deletingPathExtension
        let safeStem = stem.isEmpty ? asset.id : stem
        return "\(safeStem)_cutout.png"
    }

    private var effectiveExportBgHex: String {
        guard applyBgOnExport else { return "" }
        if isCustomBg { return colorToHex(customColor) }
        return selectedBgHex
    }

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.045, blue: 0.06).ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                // Interactive Canvas Stage
                GeometryReader { geo in
                    canvasStage(in: geo.size)
                }

                bottomControls
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
            }

            if let toast = toastText {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, 148)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await initializeMatting()
        }
        .onDisappear {
            if let sid = sessionId {
                let s = settings
                Task {
                    await HubAPI.shared.mattingClose(settings: s, sessionId: sid)
                }
            }
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: [payload.fileURL])
        }
        .alert("替换 Immich 原图？", isPresented: $showReplaceConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认替换", role: .destructive) {
                Task { await saveCutoutToImmich(replaceOriginal: true) }
            }
        } message: {
            Text("将用当前去背结果替换 Immich 中的原图，旧原图会移入回收站。")
        }
    }

    // MARK: - Top Bar
    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.light()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .liquidGlassCircle()
            }
            .buttonStyle(LiquidPressButtonStyle())

            // Live status pill
            HStack(spacing: 7) {
                Circle()
                    .fill((isInitializing || isBusy) ? Color.yellow : Color(red: 0.19, green: 0.82, blue: 0.35))
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .frame(maxWidth: .infinity)
            .liquidGlassCapsule()

            // Compare Original toggle
            Button {
                Haptics.light()
                showOriginal.toggle()
            } label: {
                Image(systemName: showOriginal ? "eye.fill" : "eye")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(showOriginal ? Color(red: 0.36, green: 0.76, blue: 1.0) : .white)
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .liquidGlassCircle(tint: showOriginal ? Color.blue.opacity(0.24) : .clear)
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(sessionId == nil)

            // Export / Save Menu
            Menu {
                Button {
                    Task { await saveCutoutToPhotos() }
                } label: {
                    Label(effectiveExportBgHex.isEmpty ? "保存透明 PNG 到相册" : "保存含底色 PNG 到相册", systemImage: "arrow.down.to.line")
                }

                Button {
                    Task { await shareCutoutPNG() }
                } label: {
                    Label(effectiveExportBgHex.isEmpty ? "分享透明 PNG 给其他 App" : "分享含底色 PNG", systemImage: "square.and.arrow.up")
                }

                Divider()

                Button {
                    Task { await saveCutoutToImmich(replaceOriginal: false) }
                } label: {
                    Label("存为新图到 Immich（保留原图）", systemImage: "plus.square.on.square")
                }

                Button(role: .destructive) {
                    showReplaceConfirm = true
                } label: {
                    Label("替换 Immich 原图", systemImage: "arrow.triangle.2.circlepath")
                }
            } label: {
                HStack(spacing: 5) {
                    if isBusy && !isInitializing {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .bold))
                    }
                    Text("导出")
                        .font(.system(size: 13.5, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .frame(height: 42)
                .contentShape(Capsule())
                .liquidGlassCapsule(tint: Color.blue.opacity(0.45))
            }
            .disabled(sessionId == nil || isBusy || isInitializing)
        }
    }

    // MARK: - Interactive Canvas Stage
    @ViewBuilder
    private func canvasStage(in stageSize: CGSize) -> some View {
        let img = baseImage ?? initialPreview
        let imgSize = img?.size ?? CGSize(width: 1, height: 1)
        let fitSize = aspectFitSize(content: imgSize, container: CGSize(width: max(80, stageSize.width - 20), height: max(80, stageSize.height - 16)))

        ZStack {
            if let displayImg = (showOriginal ? baseImage : (cutoutImage ?? baseImage)) {
                ZStack {
                    backdropView
                        .frame(width: fitSize.width, height: fitSize.height)

                    Image(uiImage: displayImg)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitSize.width, height: fitSize.height)

                    // Live translucent green/red stroke preview
                    if !liveStrokePoints.isEmpty {
                        strokeOverlay(in: fitSize)
                            .frame(width: fitSize.width, height: fitSize.height)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
                .contentShape(Rectangle())
                // Gesture attached in local unscaled image space BEFORE scaleEffect/offset for 100% exact coordinates!
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            guard sessionId != nil, !isInitializing, !isBusy else { return }
                            if toolMode == .pan {
                                panOffset = CGSize(
                                    width: lastPanOffset.width + value.translation.width * zoomScale,
                                    height: lastPanOffset.height + value.translation.height * zoomScale
                                )
                                return
                            }
                            let nx = min(1, max(0, value.location.x / max(1, fitSize.width)))
                            let ny = min(1, max(0, value.location.y / max(1, fitSize.height)))
                            let pt = CGPoint(x: nx, y: ny)
                            if let last = liveStrokePoints.last {
                                let dx = pt.x - last.x
                                let dy = pt.y - last.y
                                if dx * dx + dy * dy > 0.00002 {
                                    liveStrokePoints.append(pt)
                                }
                            } else {
                                liveStrokePoints = [pt]
                            }
                        }
                        .onEnded { _ in
                            if toolMode == .pan {
                                lastPanOffset = panOffset
                                return
                            }
                            let pts = liveStrokePoints
                            guard !pts.isEmpty else { return }
                            Task { await submitStroke(pts) }
                        }
                )
                .scaleEffect(zoomScale)
                .offset(panOffset)
            }

            if isInitializing {
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.3)
                    Text("PC GPU 正在执行 AI 精准去背…")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.white)
                    Text("BiRefNet 自动抠图 + SAM 2.1 智能画笔准备中")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.65))
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .liquidGlassRounded(22)
            }
        }
        .frame(width: stageSize.width, height: stageSize.height)
        .clipped()
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { val in
                    let next = min(6.0, max(1.0, lastZoomScale * val))
                    zoomScale = next
                    if next <= 1.01 {
                        panOffset = .zero
                        lastPanOffset = .zero
                    }
                }
                .onEnded { _ in
                    lastZoomScale = zoomScale
                }
        )
    }

    @ViewBuilder
    private var backdropView: some View {
        if isCustomBg {
            customColor
        } else if let preset = MattingColorPreset.all.first(where: { $0.hex == selectedBgHex }), !preset.hex.isEmpty {
            preset.color
        } else {
            CheckerboardView()
        }
    }

    private func strokeOverlay(in size: CGSize) -> some View {
        let isSmart = !toolMode.isManual
        let lw = isSmart
            ? max(10, 0.022 * max(size.width, size.height))
            : max(8, CGFloat(manualRadius) * max(size.width, size.height) * 2)

        return Canvas { ctx, _ in
            guard let first = liveStrokePoints.first else { return }
            let col = toolMode.tint.opacity(0.62)
            if liveStrokePoints.count == 1 {
                let cx = first.x * size.width
                let cy = first.y * size.height
                let rect = CGRect(x: cx - lw / 2, y: cy - lw / 2, width: lw, height: lw)
                ctx.fill(Path(ellipseIn: rect), with: .color(col))
            } else {
                var p = Path()
                p.move(to: CGPoint(x: first.x * size.width, y: first.y * size.height))
                for pt in liveStrokePoints.dropFirst() {
                    p.addLine(to: CGPoint(x: pt.x * size.width, y: pt.y * size.height))
                }
                ctx.stroke(p, with: .color(col), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
            }
        }
    }

    // MARK: - Bottom Liquid Glass Controls
    private var bottomControls: some View {
        VStack(spacing: 8) {
            // Hint or manual brush radius slider
            if toolMode.isManual {
                HStack(spacing: 10) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 8))
                        .foregroundColor(.white.opacity(0.6))
                    Slider(value: $manualRadius, in: 0.008...0.075)
                        .tint(toolMode.tint)
                    Image(systemName: "circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 16)
                .frame(height: 34)
                .liquidGlassCapsule()
            } else {
                Text(toolMode == .pan
                     ? "拖动查看细节，双指缩放 · 切回画笔即可继续抠图"
                     : "智能画笔：大体涂抹或轻点想保留/去除的区域，AI 自动精准选中边缘")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            // Row 1: Rich Background Color Swatches + Custom ColorPicker + History controls
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(MattingColorPreset.all) { preset in
                            let isSelected = !isCustomBg && selectedBgHex == preset.hex
                            Button {
                                Haptics.light()
                                isCustomBg = false
                                selectedBgHex = preset.hex
                            } label: {
                                ZStack {
                                    if preset.hex.isEmpty {
                                        CheckerboardView()
                                    } else {
                                        preset.color
                                    }
                                }
                                .frame(width: 24, height: 24)
                                .clipShape(Circle())
                                .overlay(
                                    Circle()
                                        .strokeBorder(isSelected ? Color.blue : Color.white.opacity(0.35), lineWidth: isSelected ? 2.5 : 1)
                                )
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }

                        ColorPicker("", selection: $customColor, supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 26, height: 26)
                            .onChange(of: customColor) { _ in
                                isCustomBg = true
                            }

                        if isCustomBg || !selectedBgHex.isEmpty {
                            Button {
                                Haptics.light()
                                applyBgOnExport.toggle()
                            } label: {
                                Text(applyBgOnExport ? "含底色" : "仅预览")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundColor(applyBgOnExport ? Color(red: 0.36, green: 0.76, blue: 1.0) : .white.opacity(0.7))
                                    .padding(.horizontal, 8)
                                    .frame(height: 24)
                                    .background(Capsule().fill(Color.white.opacity(0.14)))
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(height: 36)
                .liquidGlassCapsule()

                if zoomScale > 1.02 || panOffset != .zero {
                    Button {
                        Haptics.light()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            zoomScale = 1.0
                            lastZoomScale = 1.0
                            panOffset = .zero
                            lastPanOffset = .zero
                        }
                    } label: {
                        Text("1:1")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .contentShape(Capsule())
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }

                Button {
                    Task { await runHistoryAction("undo", label: "撤销") }
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(canUndo ? .white : .white.opacity(0.32))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(!canUndo || isBusy)

                Button {
                    Task { await runHistoryAction("redo", label: "重做") }
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(canRedo ? .white : .white.opacity(0.32))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(!canRedo || isBusy)

                Button {
                    Task { await runHistoryAction("reset", label: "重置") }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(sessionId != nil ? .white : .white.opacity(0.32))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                        .liquidGlassCircle()
                }
                .buttonStyle(LiquidPressButtonStyle())
                .disabled(sessionId == nil || isBusy)
            }

            // Row 2: Main Smart Brush Mode Dock
            HStack(spacing: 4) {
                ForEach(MattingToolMode.allCases) { mode in
                    let active = toolMode == mode
                    Button {
                        Haptics.light()
                        toolMode = mode
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: mode.icon)
                                .font(.system(size: 15, weight: .semibold))
                            Text(mode.title)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(active ? mode.tint : .white.opacity(0.78))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(active ? mode.tint.opacity(0.22) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(active ? mode.tint.opacity(0.6) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(LiquidPressButtonStyle())
                }
            }
            .padding(5)
            .liquidGlassRounded(24)
        }
    }

    // MARK: - Actions

    private func initializeMatting() async {
        isInitializing = true
        statusText = "PC GPU 自动去背中…"

        // Ensure we have a crisp normalized base image for local GPU compositing
        var sourceImg = initialPreview?.normalizedOrientation()
        if sourceImg == nil {
            if let (data, _) = try? await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "preview"),
               let ui = UIImage(data: data) {
                sourceImg = ui.normalizedOrientation()
            }
        }
        baseImage = sourceImg

        do {
            let resp = try await HubAPI.shared.mattingInit(settings: settings, assetId: asset.id)
            sessionId = resp.session_id
            origSizeText = "\(resp.orig_w)×\(resp.orig_h)"
            canUndo = resp.can_undo ?? false
            canRedo = resp.can_redo ?? false

            if baseImage == nil {
                if let (data, _) = try? await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "preview"),
                   let ui = UIImage(data: data) {
                    baseImage = ui.normalizedOrientation()
                }
            }

            if let base = baseImage,
               let comp = MattingCompositor.composite(source: base, maskBase64: resp.mask_png_b64) {
                cutoutImage = comp
            }

            let ms = Int((resp.timings_ms?.birefnet ?? resp.timings_ms?.total ?? 0).rounded())
            let gpuTag = (resp.timings_ms?.provider ?? "").contains("CUDA") ? "RTX" : "AI"
            statusText = "\(gpuTag) · 自动去背 \(ms)ms · \(origSizeText)"
            Haptics.success()
        } catch {
            statusText = "初始化失败"
            showToast("去背失败: \(error.localizedDescription)")
        }
        isInitializing = false
    }

    private func submitStroke(_ pts: [CGPoint]) async {
        guard let sid = sessionId else { return }
        let mode = toolMode
        isBusy = true
        statusText = mode.isManual ? "更新笔刷…" : "SAM 2.1 智能识别中…"
        do {
            let resp = try await HubAPI.shared.mattingRefine(
                settings: settings,
                sessionId: sid,
                mode: mode.rawValue,
                points: pts,
                radius: manualRadius
            )
            if let base = baseImage,
               let comp = MattingCompositor.composite(source: base, maskBase64: resp.mask_png_b64) {
                cutoutImage = comp
            }
            canUndo = resp.can_undo ?? false
            canRedo = resp.can_redo ?? false
            let ms = Int((resp.elapsed_ms ?? 0).rounded())
            statusText = "\(mode.title)完成 · \(ms)ms"
            Haptics.light()
        } catch {
            statusText = "微调失败"
            showToast(error.localizedDescription)
        }
        liveStrokePoints = []
        isBusy = false
    }

    private func runHistoryAction(_ action: String, label: String) async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        statusText = "\(label)中…"
        do {
            let resp = try await HubAPI.shared.mattingStep(settings: settings, action: action, sessionId: sid)
            if let base = baseImage,
               let comp = MattingCompositor.composite(source: base, maskBase64: resp.mask_png_b64) {
                cutoutImage = comp
            }
            canUndo = resp.can_undo ?? false
            canRedo = resp.can_redo ?? false
            statusText = "已\(label)"
            Haptics.light()
        } catch {
            showToast(error.localizedDescription)
        }
        isBusy = false
    }

    private func saveCutoutToPhotos() async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        let bg = effectiveExportBgHex
        statusText = bg.isEmpty ? "生成无损透明 PNG…" : "生成含底色 PNG…"
        do {
            let pngData = try await HubAPI.shared.mattingExportPNG(
                settings: settings,
                sessionId: sid,
                assetId: asset.id,
                name: asset.displayName,
                bgColor: bg
            )
            try await OriginalFileHelper.saveToPhotos(data: pngData, filename: exportFilename, mime: "image/png")
            Haptics.success()
            statusText = "已保存到相册 (PNG)"
            showToast(bg.isEmpty ? "无损透明 PNG 已保存到 iPhone 相册" : "含背景色 PNG 已保存到 iPhone 相册")
        } catch {
            statusText = "保存失败"
            showToast("保存失败: \(error.localizedDescription)")
        }
        isBusy = false
    }

    private func shareCutoutPNG() async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        let bg = effectiveExportBgHex
        statusText = "生成无损 PNG…"
        do {
            let pngData = try await HubAPI.shared.mattingExportPNG(
                settings: settings,
                sessionId: sid,
                assetId: asset.id,
                name: asset.displayName,
                bgColor: bg
            )
            let url = try OriginalFileHelper.writeTempFile(data: pngData, suggestedName: exportFilename, mime: "image/png")
            sharePayload = SharePayload(fileURL: url)
            statusText = "已准备 PNG 分享"
        } catch {
            statusText = "分享失败"
            showToast("导出失败: \(error.localizedDescription)")
        }
        isBusy = false
    }

    private func saveCutoutToImmich(replaceOriginal: Bool) async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        let bg = effectiveExportBgHex
        statusText = replaceOriginal ? "正在替换 Immich 原图…" : "正在存为新图到 Immich…"
        do {
            let res = try await HubAPI.shared.mattingSaveToImmich(
                settings: settings,
                sessionId: sid,
                assetId: asset.id,
                name: asset.displayName,
                replaceOriginal: replaceOriginal,
                bgColor: bg
            )
            Haptics.success()
            if replaceOriginal, let nid = res.new_id {
                onAssetReplaced?(asset.id, nid)
                dismiss()
            } else {
                statusText = "已存为新图 (保留原图)"
                showToast("去背 PNG 已存为新图：\(res.filename ?? exportFilename)")
            }
        } catch {
            statusText = "保存失败"
            showToast("保存失败: \(error.localizedDescription)")
        }
        isBusy = false
    }

    private func aspectFitSize(content: CGSize, container: CGSize) -> CGSize {
        guard content.width > 0, content.height > 0, container.width > 0, container.height > 0 else {
            return container
        }
        let scale = min(container.width / content.width, container.height / content.height)
        return CGSize(width: max(1, content.width * scale), height: max(1, content.height * scale))
    }

    private func showToast(_ msg: String) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            toastText = msg
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            await MainActor.run {
                if toastText == msg {
                    withAnimation { toastText = nil }
                }
            }
        }
    }
}
