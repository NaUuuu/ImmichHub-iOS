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

// MARK: - Native UIKit 2-Finger Pinch+Pan Lock Canvas + 1-Finger Brush Overlay

private enum CheckerPatternCache {
    static let patternColor: UIColor = {
        let sz: CGFloat = 20
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: sz, height: sz))
        let img = renderer.image { ctx in
            UIColor(white: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: sz, height: sz))
            UIColor(white: 0.24, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: sz / 2, height: sz / 2))
            ctx.fill(CGRect(x: sz / 2, y: sz / 2, width: sz / 2, height: sz / 2))
        }
        return UIColor(patternImage: img)
    }()
}

private final class MattingStrokeOverlayView: UIView {
    var isDrawingEnabled: Bool = true
    var strokeColor: UIColor = UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 0.62)
    var isManualBrush: Bool = false
    var manualRadiusNorm: CGFloat = 0.024
    weak var scrollView: UIScrollView?
    var onStrokeComplete: (([CGPoint]) -> Void)?

    private let shapeLayer = CAShapeLayer()
    private var livePoints: [CGPoint] = []
    private var isTrackingStroke = false
    private var strokeCancelled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        shapeLayer.fillColor = UIColor.clear.cgColor
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        layer.addSublayer(shapeLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func clearPreview() {
        livePoints.removeAll()
        shapeLayer.path = nil
    }

    private func cancelStroke() {
        isTrackingStroke = false
        strokeCancelled = true
        clearPreview()
    }

    private func currentLineWidth() -> CGFloat {
        let baseMax = max(bounds.width, bounds.height)
        if isManualBrush {
            return max(3, manualRadiusNorm * baseMax * 2)
        }
        let z = max(1.0, scrollView?.zoomScale ?? 1.0)
        return max(4, 15.0 / z)
    }

    private func redrawPreview() {
        guard !livePoints.isEmpty, bounds.width > 0, bounds.height > 0 else {
            shapeLayer.path = nil
            return
        }
        let lw = currentLineWidth()
        shapeLayer.strokeColor = strokeColor.cgColor
        shapeLayer.lineWidth = lw

        let path = UIBezierPath()
        let first = CGPoint(x: livePoints[0].x * bounds.width, y: livePoints[0].y * bounds.height)
        if livePoints.count == 1 {
            // Draw crisp dot using tiny line segment with round cap
            path.move(to: first)
            path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y + 0.1))
        } else {
            path.move(to: first)
            for pt in livePoints.dropFirst() {
                path.addLine(to: CGPoint(x: pt.x * bounds.width, y: pt.y * bounds.height))
            }
        }
        shapeLayer.path = path.cgPath
    }

    private func normalizedPoint(from touch: UITouch) -> CGPoint {
        let loc = touch.location(in: self)
        let nx = min(1, max(0, loc.x / max(1, bounds.width)))
        let ny = min(1, max(0, loc.y / max(1, bounds.height)))
        return CGPoint(x: nx, y: ny)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let totalTouches = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if totalTouches >= 2 {
            // Second finger landed -> immediately abort brush stroke so 2-finger pinch/pan takes over cleanly
            cancelStroke()
            return
        }
        if let sv = scrollView, sv.isZooming || sv.isDragging || sv.isDecelerating {
            cancelStroke()
            return
        }
        guard isDrawingEnabled, let touch = touches.first else { return }
        isTrackingStroke = true
        strokeCancelled = false
        livePoints = [normalizedPoint(from: touch)]
        redrawPreview()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let totalTouches = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if totalTouches >= 2 {
            cancelStroke()
            return
        }
        guard isTrackingStroke, !strokeCancelled, let touch = touches.first else { return }
        let pt = normalizedPoint(from: touch)
        if let last = livePoints.last {
            let dx = pt.x - last.x
            let dy = pt.y - last.y
            if dx * dx + dy * dy > 0.000015 {
                livePoints.append(pt)
                redrawPreview()
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isTrackingStroke, !strokeCancelled else {
            cancelStroke()
            return
        }
        let remaining = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? 0
        if remaining > 0 {
            cancelStroke()
            return
        }
        let finished = livePoints
        isTrackingStroke = false
        if !finished.isEmpty {
            onStrokeComplete?(finished)
        } else {
            clearPreview()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelStroke()
    }
}

private final class MattingScrollView: UIScrollView {
    var onLayoutBounds: ((CGSize) -> Void)?
    private var prevSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != prevSize && bounds.width > 10 && bounds.height > 10 {
            prevSize = bounds.size
            onLayoutBounds?(bounds.size)
        }
    }
}

private struct MattingInteractiveCanvas: UIViewRepresentable {
    let displayImage: UIImage
    let ghostOriginalImage: UIImage?
    let showGhostUnderlay: Bool
    let backdropUIColor: UIColor? // nil = transparent checkerboard
    let isPanOnlyMode: Bool
    let isDrawingEnabled: Bool
    let strokeUIColor: UIColor
    let isManualBrush: Bool
    let manualRadius: Double
    let resetZoomToken: Int
    let clearStrokeToken: Int
    let onStrokeComplete: ([CGPoint]) -> Void
    let onTransformedChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let sv = MattingScrollView()
        sv.delegate = context.coordinator
        sv.backgroundColor = .clear
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.minimumZoomScale = 1.0
        sv.maximumZoomScale = 8.0
        sv.bouncesZoom = true
        sv.bounces = true
        sv.delaysContentTouches = false
        sv.canCancelContentTouches = true
        sv.decelerationRate = .fast
        sv.panGestureRecognizer.minimumNumberOfTouches = isPanOnlyMode ? 1 : 2
        sv.panGestureRecognizer.cancelsTouchesInView = true
        sv.pinchGestureRecognizer?.cancelsTouchesInView = true

        let coord = context.coordinator
        sv.onLayoutBounds = { [weak sv, weak coord] _ in
            guard let sv = sv, let coord = coord else { return }
            let sz = coord.parent.displayImage.size
            if coord.lastBoundsSize != sv.bounds.size {
                coord.lastBoundsSize = sv.bounds.size
                coord.lastImageSize = sz
                coord.layoutFitFrame(in: sv, imageSize: sz)
            }
        }

        let container = UIView()
        container.clipsToBounds = true
        container.layer.cornerRadius = 10
        container.layer.borderWidth = 0.75
        container.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor

        let bgView = UIView()
        bgView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(bgView)

        // Subtle ghosted original underlay (Windows Photos style) so removed regions remain faintly visible while editing!
        let ghostView = UIImageView()
        ghostView.contentMode = .scaleToFill
        ghostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ghostView.alpha = showGhostUnderlay ? 0.28 : 0.0
        container.addSubview(ghostView)

        let imgView = UIImageView()
        imgView.contentMode = .scaleToFill
        imgView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(imgView)

        let strokeView = MattingStrokeOverlayView()
        strokeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        strokeView.scrollView = sv
        container.addSubview(strokeView)

        sv.addSubview(container)

        context.coordinator.scrollView = sv
        context.coordinator.containerView = container
        context.coordinator.bgView = bgView
        context.coordinator.ghostView = ghostView
        context.coordinator.imageView = imgView
        context.coordinator.strokeView = strokeView
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        sv.panGestureRecognizer.minimumNumberOfTouches = isPanOnlyMode ? 1 : 2
        coord.bgView?.backgroundColor = backdropUIColor ?? CheckerPatternCache.patternColor
        coord.ghostView?.image = ghostOriginalImage
        let targetGhostAlpha: CGFloat = showGhostUnderlay ? 0.28 : 0.0
        if let gv = coord.ghostView, abs(gv.alpha - targetGhostAlpha) > 0.01 {
            UIView.animate(withDuration: 0.18) {
                gv.alpha = targetGhostAlpha
            }
        }
        coord.imageView?.image = displayImage

        if let st = coord.strokeView {
            st.isDrawingEnabled = isDrawingEnabled && !isPanOnlyMode
            st.strokeColor = strokeUIColor
            st.isManualBrush = isManualBrush
            st.manualRadiusNorm = CGFloat(manualRadius)
            st.onStrokeComplete = { pts in
                onStrokeComplete(pts)
            }
            if coord.lastClearToken != clearStrokeToken {
                coord.lastClearToken = clearStrokeToken
                st.clearPreview()
            }
        }

        // Layout fit size if bounds or image aspect changed
        let imgSz = displayImage.size
        if sv.bounds.width > 10 && sv.bounds.height > 10 {
            let needsLayout = coord.lastBoundsSize != sv.bounds.size || coord.lastImageSize != imgSz
            if needsLayout {
                coord.lastBoundsSize = sv.bounds.size
                coord.lastImageSize = imgSz
                coord.layoutFitFrame(in: sv, imageSize: imgSz)
            }
        }

        if coord.lastResetToken != resetZoomToken {
            coord.lastResetToken = resetZoomToken
            sv.setZoomScale(1.0, animated: true)
            coord.updateInsets(for: sv, animated: true)
            DispatchQueue.main.async {
                onTransformedChanged(false)
            }
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: MattingInteractiveCanvas
        weak var scrollView: UIScrollView?
        var containerView: UIView?
        var bgView: UIView?
        var ghostView: UIImageView?
        var imageView: UIImageView?
        var strokeView: MattingStrokeOverlayView?

        var lastBoundsSize: CGSize = .zero
        var lastImageSize: CGSize = .zero
        var lastResetToken: Int = 0
        var lastClearToken: Int = 0
        private var lastReportedTransformed: Bool = false

        init(_ parent: MattingInteractiveCanvas) {
            self.parent = parent
        }

        func layoutFitFrame(in sv: UIScrollView, imageSize: CGSize) {
            guard let container = containerView else { return }
            let padW: CGFloat = 20
            let padH: CGFloat = 16
            let availW = max(80, sv.bounds.width - padW)
            let availH = max(80, sv.bounds.height - padH)
            let iw = max(1, imageSize.width)
            let ih = max(1, imageSize.height)
            let scale = min(availW / iw, availH / ih)
            let fitSize = CGSize(width: floor(iw * scale), height: floor(ih * scale))

            let currentZoom = sv.zoomScale
            if abs(currentZoom - 1.0) > 0.01 {
                sv.setZoomScale(1.0, animated: false)
            }
            container.transform = .identity
            container.frame = CGRect(origin: .zero, size: fitSize)
            bgView?.frame = container.bounds
            ghostView?.frame = container.bounds
            imageView?.frame = container.bounds
            strokeView?.frame = container.bounds
            sv.contentSize = fitSize
            updateInsets(for: sv, animated: false)
            sv.contentOffset = CGPoint(x: -sv.contentInset.left, y: -sv.contentInset.top)
        }

        func updateInsets(for sv: UIScrollView, animated: Bool) {
            guard let container = containerView else { return }
            let bw = sv.bounds.width
            let bh = sv.bounds.height
            let cw = container.frame.width
            let ch = container.frame.height

            let insetX: CGFloat
            let insetY: CGFloat
            if sv.zoomScale > 1.02 {
                // Generous pan margin when zoomed so user can drag even image corners/edges to center and lock them there!
                insetX = max((bw - cw) * 0.5, bw * 0.35)
                insetY = max((bh - ch) * 0.5, bh * 0.35)
            } else {
                insetX = max(0, (bw - cw) * 0.5)
                insetY = max(0, (bh - ch) * 0.5)
            }
            let newInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
            if animated {
                UIView.animate(withDuration: 0.22) {
                    sv.contentInset = newInset
                }
            } else {
                sv.contentInset = newInset
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            containerView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            updateInsets(for: scrollView, animated: false)
            reportTransformState(scrollView)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            reportTransformState(scrollView)
        }

        private func reportTransformState(_ sv: UIScrollView) {
            let zoomed = sv.zoomScale > 1.02
            if zoomed != lastReportedTransformed {
                lastReportedTransformed = zoomed
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onTransformedChanged(zoomed)
                }
            }
        }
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
    var isOpenList: Bool = false
    var onSavedToImmich: ((_ oldId: String, _ newId: String, _ filename: String?, _ replaced: Bool) -> Void)? = nil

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
    @State private var isPreviewResult = false // false = Windows Photos style faint ghost underlay for easy adjustment; true = pure final result preview
    @State private var showOriginal = false
    @State private var canUndo = false
    @State private var canRedo = false
    @State private var showReplaceConfirm = false

    // Interactive zoom/pan & stroke tokens
    @State private var isCanvasZoomed = false
    @State private var resetZoomToken = 0
    @State private var clearStrokeToken = 0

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
                let ol = isOpenList
                Task {
                    if ol {
                        await OpenListAPI.shared.mattingClose(settings: s, sessionId: sid)
                    } else {
                        await HubAPI.shared.mattingClose(settings: s, sessionId: sid)
                    }
                }
            }
        }
        .sheet(item: $sharePayload) { payload in
            ActivityView(activityItems: [payload.fileURL])
        }
        .alert(isOpenList ? "替换网盘原图？" : "替换 Immich 原图？", isPresented: $showReplaceConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认替换", role: .destructive) {
                Task { await saveCutoutToImmich(replaceOriginal: true) }
            }
        } message: {
            Text(isOpenList ? "将用当前去背结果替换网盘中的原图。" : "将用当前去背结果替换 Immich 中的原图，旧原图会移入回收站。")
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

            // Toggle: Ghost Edit View (faint original in removed areas) vs Pure Result Preview
            Button {
                Haptics.light()
                showOriginal = false
                isPreviewResult.toggle()
            } label: {
                Text(isPreviewResult ? "成品" : "透视")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(isPreviewResult ? Color(red: 0.36, green: 0.78, blue: 1.0) : .white)
                    .padding(.horizontal, 11)
                    .frame(height: 40)
                    .contentShape(Capsule())
                    .liquidGlassCapsule(tint: isPreviewResult ? Color.blue.opacity(0.26) : .clear)
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(sessionId == nil)

            // Compare Original toggle
            Button {
                Haptics.light()
                showOriginal.toggle()
            } label: {
                Image(systemName: showOriginal ? "photo.fill" : "photo")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(showOriginal ? Color(red: 1.0, green: 0.84, blue: 0.04) : .white)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .liquidGlassCircle(tint: showOriginal ? Color.yellow.opacity(0.24) : .clear)
            }
            .buttonStyle(LiquidPressButtonStyle())
            .disabled(sessionId == nil)

            // Export / Save Menu
            Menu {
                Button {
                    Task { await downloadCutoutLocally() }
                } label: {
                    Label(effectiveExportBgHex.isEmpty ? "下载透明 PNG 到本地管理" : "下载含底色 PNG 到本地管理", systemImage: "arrow.down.circle")
                }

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
                    Label(isOpenList ? "另存为网盘新图（保留原图）" : "存为新图到 Immich（保留原图）", systemImage: "plus.square.on.square")
                }

                Button(role: .destructive) {
                    showReplaceConfirm = true
                } label: {
                    Label(isOpenList ? "替换网盘原图" : "替换 Immich 原图", systemImage: "arrow.triangle.2.circlepath")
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

    // MARK: - Interactive Canvas Stage (Native 2-Finger Pinch+Pan Lock & 1-Finger Smart Brush)
    @ViewBuilder
    private func canvasStage(in stageSize: CGSize) -> some View {
        ZStack {
            if let displayImg = (showOriginal ? baseImage : (cutoutImage ?? baseImage)) {
                MattingInteractiveCanvas(
                    displayImage: displayImg,
                    ghostOriginalImage: baseImage,
                    showGhostUnderlay: !isPreviewResult && !showOriginal && cutoutImage != nil,
                    backdropUIColor: currentBackdropUIColor,
                    isPanOnlyMode: toolMode == .pan,
                    isDrawingEnabled: sessionId != nil && !isInitializing && !isBusy,
                    strokeUIColor: UIColor(toolMode.tint.opacity(0.62)),
                    isManualBrush: toolMode.isManual,
                    manualRadius: manualRadius,
                    resetZoomToken: resetZoomToken,
                    clearStrokeToken: clearStrokeToken,
                    onStrokeComplete: { pts in
                        Task { await submitStroke(pts) }
                    },
                    onTransformedChanged: { zoomed in
                        isCanvasZoomed = zoomed
                    }
                )
                .frame(width: stageSize.width, height: stageSize.height)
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
    }

    private var currentBackdropUIColor: UIColor? {
        if isCustomBg {
            return UIColor(customColor)
        }
        if let preset = MattingColorPreset.all.first(where: { $0.hex == selectedBgHex }), !preset.hex.isEmpty {
            return UIColor(preset.color)
        }
        return nil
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
                     ? "单指/双指均可缩放与拖动固定位置 · 切回画笔即可精修细节"
                     : "单指智能涂抹选区 · 随时双指放大并拖动固定位置，方便精修细节")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            // Row 1: Rich Background Color Swatches (cleanly clipped & edge-faded inside capsule!) + History controls
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(MattingColorPreset.all) { preset in
                            let isSelected = !isCustomBg && selectedBgHex == preset.hex
                            Button {
                                Haptics.light()
                                isCustomBg = false
                                selectedBgHex = preset.hex
                                if !preset.hex.isEmpty {
                                    isPreviewResult = true
                                }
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
                                isPreviewResult = true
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
                    .padding(.horizontal, 12)
                }
                .mask(
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 14)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 14)
                    }
                )
                .padding(.horizontal, 3)
                .frame(height: 36)
                .clipShape(Capsule())
                .liquidGlassCapsule()

                if isCanvasZoomed {
                    Button {
                        Haptics.light()
                        resetZoomToken += 1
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

        // Ensure we have a crisp normalized base image for local GPU compositing (off main thread!)
        var sourceImg: UIImage?
        if let initPrev = initialPreview {
            sourceImg = await Task.detached(priority: .userInitiated) {
                initPrev.normalizedOrientation()
            }.value
        }
        if sourceImg == nil {
            if isOpenList {
                if let ui = try? await OpenListAPI.shared.fetchImage(settings: settings, fileId: asset.id, mode: "preview") {
                    sourceImg = await Task.detached(priority: .userInitiated) { ui.normalizedOrientation() }.value
                }
            } else if let (data, _) = try? await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "preview"),
               let ui = UIImage(data: data) {
                sourceImg = await Task.detached(priority: .userInitiated) { ui.normalizedOrientation() }.value
            }
        }
        baseImage = sourceImg

        do {
            let resp: MattingInitResponse
            if isOpenList {
                resp = try await OpenListAPI.shared.mattingInit(settings: settings, fileId: asset.id)
            } else {
                resp = try await HubAPI.shared.mattingInit(settings: settings, assetId: asset.id)
            }
            sessionId = resp.session_id
            origSizeText = "\(resp.orig_w)×\(resp.orig_h)"
            canUndo = resp.can_undo ?? false
            canRedo = resp.can_redo ?? false

            if baseImage == nil {
                if isOpenList {
                    if let ui = try? await OpenListAPI.shared.fetchImage(settings: settings, fileId: asset.id, mode: "preview") {
                        baseImage = ui.normalizedOrientation()
                    }
                } else if let (data, _) = try? await HubAPI.shared.fetchImageData(settings: settings, assetId: asset.id, kind: "preview"),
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
            let resp: MattingStepResponse
            if isOpenList {
                resp = try await OpenListAPI.shared.mattingRefine(
                    settings: settings,
                    sessionId: sid,
                    mode: mode.rawValue,
                    points: pts,
                    radius: manualRadius
                )
            } else {
                resp = try await HubAPI.shared.mattingRefine(
                    settings: settings,
                    sessionId: sid,
                    mode: mode.rawValue,
                    points: pts,
                    radius: manualRadius
                )
            }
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
        clearStrokeToken += 1
        isBusy = false
    }

    private func runHistoryAction(_ action: String, label: String) async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        statusText = "\(label)中…"
        do {
            let resp: MattingStepResponse
            if isOpenList {
                resp = try await OpenListAPI.shared.mattingStep(settings: settings, action: action, sessionId: sid)
            } else {
                resp = try await HubAPI.shared.mattingStep(settings: settings, action: action, sessionId: sid)
            }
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

    private func downloadCutoutLocally() async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        let bg = effectiveExportBgHex
        statusText = bg.isEmpty ? "生成无损透明 PNG…" : "生成含底色 PNG…"
        do {
            let pngData: Data
            if isOpenList {
                pngData = try await OpenListAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    fileId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            } else {
                pngData = try await HubAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    assetId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            }
            _ = try await LocalDownloadsManager.shared.saveDownload(
                data: pngData,
                suggestedName: exportFilename,
                mime: "image/png",
                source: "去背 PNG"
            )
            Haptics.success()
            statusText = "已下载到本地管理"
            showToast("已下载到「下载」管理（离线可用）")
        } catch {
            statusText = "下载失败"
            showToast("下载失败: \(error.localizedDescription)")
        }
        isBusy = false
    }

    private func saveCutoutToPhotos() async {
        guard let sid = sessionId, !isBusy else { return }
        isBusy = true
        let bg = effectiveExportBgHex
        statusText = bg.isEmpty ? "生成无损透明 PNG…" : "生成含底色 PNG…"
        do {
            let pngData: Data
            if isOpenList {
                pngData = try await OpenListAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    fileId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            } else {
                pngData = try await HubAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    assetId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            }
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
            let pngData: Data
            if isOpenList {
                pngData = try await OpenListAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    fileId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            } else {
                pngData = try await HubAPI.shared.mattingExportPNG(
                    settings: settings,
                    sessionId: sid,
                    assetId: asset.id,
                    name: asset.displayName,
                    bgColor: bg
                )
            }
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
        statusText = replaceOriginal
            ? (isOpenList ? "正在替换网盘原图…" : "正在替换 Immich 原图…")
            : (isOpenList ? "正在另存为网盘新图…" : "正在存为新图到 Immich…")
        do {
            let res: MattingSaveResponse
            if isOpenList {
                res = try await OpenListAPI.shared.mattingSave(
                    settings: settings,
                    sessionId: sid,
                    fileId: asset.id,
                    name: asset.displayName,
                    replaceOriginal: replaceOriginal,
                    bgColor: bg
                )
            } else {
                res = try await HubAPI.shared.mattingSaveToImmich(
                    settings: settings,
                    sessionId: sid,
                    assetId: asset.id,
                    name: asset.displayName,
                    replaceOriginal: replaceOriginal,
                    bgColor: bg
                )
            }
            Haptics.success()
            if let nid = res.new_id, !nid.isEmpty {
                onSavedToImmich?(asset.id, nid, res.filename, replaceOriginal)
                dismiss()
            } else {
                statusText = replaceOriginal ? "已替换原图" : "已存为新图"
                dismiss()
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
