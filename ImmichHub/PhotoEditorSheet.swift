import SwiftUI
import UIKit

enum CropAspectPreset: String, CaseIterable, Identifiable {
    case free = "自由"
    case original = "原图"
    case square = "1:1"
    case r4x3 = "4:3"
    case r3x4 = "3:4"
    case r16x9 = "16:9"
    case r9x16 = "9:16"
    case r3x2 = "3:2"
    case r2x3 = "2:3"

    var id: String { rawValue }

    func targetRatio(imageSize: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original:
            guard imageSize.height > 0 else { return nil }
            return imageSize.width / imageSize.height
        case .square: return 1.0
        case .r4x3: return 4.0 / 3.0
        case .r3x4: return 3.0 / 4.0
        case .r16x9: return 16.0 / 9.0
        case .r9x16: return 9.0 / 16.0
        case .r3x2: return 3.0 / 2.0
        case .r2x3: return 2.0 / 3.0
        }
    }
}

private enum CropHandle {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, bottom, left, right
    case move
}

/// Interactive full-frame draggable crop box editor with 8 handles, rule-of-thirds grid,
/// fixed aspect ratio presets, rotation, flip, and iOS 27 Liquid Glass controls.
struct PhotoEditorSheet: View {
    let sourceImage: UIImage
    let assetName: String
    let onSave: (Data, Bool, Bool) async -> Void

    @Environment(\.dismiss) var dismiss

    @State private var rotationSteps: Int = 0
    @State private var flipH = false
    @State private var flipV = false
    @State private var selectedRatio: CropAspectPreset = .free
    /// Normalized crop box in [0, 1] x [0, 1]; starts full-selected!
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var dragStartRect: CGRect?
    @State private var activeHandle: CropHandle?
    @State private var saving = false
    @State private var sourceHasAlpha = false
    /// Cached normalized/transformed display image so 60/120fps crop dragging NEVER re-renders an 8K image on the main thread!
    @State private var normalizedBase: UIImage?
    @State private var displayImage: UIImage?

    private var activeImage: UIImage {
        displayImage ?? normalizedBase ?? sourceImage
    }

    private var pixelSize: CGSize {
        let img = activeImage
        return CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
    }

    private func rebuildDisplayImage() {
        let base = normalizedBase ?? sourceImage
        let rot = rotationSteps
        let fh = flipH
        let fv = flipV
        if rot == 0 && !fh && !fv {
            displayImage = base
            return
        }
        Task.detached(priority: .userInitiated) {
            let rendered = Self.applyTransform(to: base, rotationSteps: rot, flipH: fh, flipV: fv, cropRect: nil)
            await MainActor.run {
                if self.rotationSteps == rot && self.flipH == fh && self.flipV == fv {
                    self.displayImage = rendered
                }
            }
        }
    }

    private func triggerSave(saveAsNew: Bool) {
        Haptics.medium()
        saving = true
        let base = normalizedBase ?? sourceImage
        let rot = rotationSteps
        let fh = flipH
        let fv = flipV
        let rect = cropRect
        Task {
            let (data, keepPNG): (Data?, Bool) = await Task.detached(priority: .userInitiated) {
                let norm = base.normalizedOrientation()
                let finalImg = Self.applyTransform(to: norm, rotationSteps: rot, flipH: fh, flipV: fv, cropRect: rect)
                let png = finalImg.hasAlphaTransparency()
                let encoded = png ? finalImg.pngData() : finalImg.jpegData(compressionQuality: 0.95)
                return (encoded, png)
            }.value
            if let data = data {
                await onSave(data, saveAsNew, keepPNG)
            }
            await MainActor.run {
                saving = false
                dismiss()
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 12) {
                // Top Liquid Glass Bar
                HStack {
                    Button {
                        Haptics.light()
                        dismiss()
                    } label: {
                        Text("取消")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white.opacity(0.9))
                            .padding(.horizontal, 16)
                            .frame(height: 40)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(LiquidPressButtonStyle())

                    Spacer()

                    Text("裁剪编辑")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)

                    Spacer()

                    Menu {
                        Button {
                            triggerSave(saveAsNew: false)
                        } label: {
                            Label("替换原图", systemImage: "arrow.triangle.2.circlepath")
                        }

                        Button {
                            triggerSave(saveAsNew: true)
                        } label: {
                            Label("存为新图（保留原图）", systemImage: "plus.square.on.square")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if saving {
                                ProgressView().tint(.white).scaleEffect(0.75)
                            }
                            Text(saving ? "保存中" : "保存")
                                .font(.system(size: 14, weight: .semibold))
                            if !saving {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .bold))
                            }
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .contentShape(Capsule())
                        .liquidGlassCapsule(tint: Color(red: 0.19, green: 0.82, blue: 0.35).opacity(0.42))
                    }
                    .disabled(saving)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                // Interactive Crop Canvas Stage
                GeometryReader { stage in
                    let img = activeImage
                    let imgSize = CGSize(width: max(1, img.size.width), height: max(1, img.size.height))
                    let pad: CGFloat = 18
                    let availW = max(60, stage.size.width - pad * 2)
                    let availH = max(60, stage.size.height - pad * 2)
                    let fitScale = min(availW / imgSize.width, availH / imgSize.height)
                    let dispW = imgSize.width * fitScale
                    let dispH = imgSize.height * fitScale
                    let dispSize = CGSize(width: dispW, height: dispH)

                    ZStack {
                        ZStack {
                            if sourceHasAlpha {
                                CropCheckerboardView()
                            }
                            Image(uiImage: img)
                                .resizable()
                        }
                        .frame(width: dispW, height: dispH)
                        .overlay {
                            cropOverlay(dispSize: dispSize, realSize: pixelSize)
                        }
                            .coordinateSpace(name: "cropStage")
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named("cropStage"))
                                    .onChanged { val in
                                        handleDragChanged(val, dispSize: dispSize, imgSize: imgSize)
                                    }
                                    .onEnded { _ in
                                        dragStartRect = nil
                                        activeHandle = nil
                                    }
                            )
                    }
                    .frame(width: stage.size.width, height: stage.size.height)
                }

                // Bottom iOS 27 Liquid Glass Controls
                VStack(spacing: 10) {
                    // Aspect Ratio Preset Pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(CropAspectPreset.allCases) { preset in
                                let isSelected = (selectedRatio == preset)
                                Button {
                                    Haptics.light()
                                    applyPreset(preset, imgSize: pixelSize)
                                } label: {
                                    Text(preset.rawValue)
                                        .font(.system(size: 12.5, weight: isSelected ? .bold : .medium))
                                        .foregroundColor(isSelected ? .black : .white.opacity(0.85))
                                        .padding(.horizontal, 12)
                                        .frame(height: 30)
                                        .background(
                                            isSelected
                                                ? AnyShapeStyle(Color.white)
                                                : AnyShapeStyle(Color.white.opacity(0.12)),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(LiquidPressButtonStyle(scale: 0.93))
                            }
                        }
                        .padding(.horizontal, 6)
                    }

                    // Transform Action Buttons
                    HStack(spacing: 4) {
                        editorActionButton(icon: "rotate.left", label: "左旋") {
                            let c = cropRect
                            cropRect = CGRect(x: c.minY, y: 1 - c.maxX, width: c.height, height: c.width)
                            rotationSteps = (rotationSteps + 3) % 4
                            rebuildDisplayImage()
                            if selectedRatio != .free {
                                let swapped = CGSize(width: pixelSize.height, height: pixelSize.width)
                                applyPreset(selectedRatio, imgSize: swapped)
                            }
                        }
                        editorActionButton(icon: "rotate.right", label: "右旋") {
                            let c = cropRect
                            cropRect = CGRect(x: 1 - c.maxY, y: c.minX, width: c.height, height: c.width)
                            rotationSteps = (rotationSteps + 1) % 4
                            rebuildDisplayImage()
                            if selectedRatio != .free {
                                let swapped = CGSize(width: pixelSize.height, height: pixelSize.width)
                                applyPreset(selectedRatio, imgSize: swapped)
                            }
                        }
                        editorActionButton(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right", label: "水平") {
                            cropRect.origin.x = 1 - cropRect.maxX
                            if rotationSteps % 2 == 0 { flipH.toggle() } else { flipV.toggle() }
                            rebuildDisplayImage()
                        }
                        editorActionButton(icon: "arrow.up.and.down.righttriangle.up.righttriangle.down", label: "垂直") {
                            cropRect.origin.y = 1 - cropRect.maxY
                            if rotationSteps % 2 == 0 { flipV.toggle() } else { flipH.toggle() }
                            rebuildDisplayImage()
                        }
                        editorActionButton(icon: "arrow.counterclockwise", label: "重置") {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                rotationSteps = 0
                                flipH = false
                                flipV = false
                                selectedRatio = .free
                                cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                            }
                            rebuildDisplayImage()
                        }
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 10)
                .liquidGlassRounded(26)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            let src = sourceImage
            let (norm, alpha): (UIImage, Bool) = await Task.detached(priority: .userInitiated) {
                let n = src.normalizedOrientation()
                return (n, n.hasAlphaTransparency())
            }.value
            await MainActor.run {
                normalizedBase = norm
                if displayImage == nil {
                    displayImage = norm
                }
                sourceHasAlpha = alpha
            }
        }
    }

    private func editorActionButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(LiquidPressButtonStyle(scale: 0.93))
    }

    // MARK: - Crop Frame Visual Overlay
    @ViewBuilder
    private func cropOverlay(dispSize: CGSize, realSize: CGSize) -> some View {
        let box = CGRect(
            x: cropRect.minX * dispSize.width,
            y: cropRect.minY * dispSize.height,
            width: cropRect.width * dispSize.width,
            height: cropRect.height * dispSize.height
        )
        let outW = max(1, Int(round(cropRect.width * realSize.width)))
        let outH = max(1, Int(round(cropRect.height * realSize.height)))

        ZStack(alignment: .topLeading) {
            // Outside dark dimming mask using even-odd cutout
            Path { path in
                path.addRect(CGRect(origin: .zero, size: dispSize))
                path.addRect(box)
            }
            .fill(Color.black.opacity(0.62), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // Rule of thirds grid inside crop rect
            Path { path in
                let x1 = box.minX + box.width / 3
                let x2 = box.minX + box.width * 2 / 3
                let y1 = box.minY + box.height / 3
                let y2 = box.minY + box.height * 2 / 3
                path.move(to: CGPoint(x: x1, y: box.minY))
                path.addLine(to: CGPoint(x: x1, y: box.maxY))
                path.move(to: CGPoint(x: x2, y: box.minY))
                path.addLine(to: CGPoint(x: x2, y: box.maxY))
                path.move(to: CGPoint(x: box.minX, y: y1))
                path.addLine(to: CGPoint(x: box.maxX, y: y1))
                path.move(to: CGPoint(x: box.minX, y: y2))
                path.addLine(to: CGPoint(x: box.maxX, y: y2))
            }
            .stroke(Color.white.opacity(0.32), lineWidth: 0.7)
            .allowsHitTesting(false)

            // Crisp border around crop rect
            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .allowsHitTesting(false)

            // Bold L-shaped corner brackets & edge bars
            CropCornerBrackets(box: box)
                .allowsHitTesting(false)

            // Live pixel size badge
            Text("\(outW) × \(outH)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.black.opacity(0.62), in: Capsule())
                .position(x: box.midX, y: max(16, box.minY + 18))
                .allowsHitTesting(false)
        }
        .frame(width: dispSize.width, height: dispSize.height)
    }

    // MARK: - Aspect Ratio Application
    private func applyPreset(_ preset: CropAspectPreset, imgSize: CGSize) {
        selectedRatio = preset
        guard let target = preset.targetRatio(imageSize: imgSize), imgSize.width > 0, imgSize.height > 0 else {
            return
        }
        let imgRatio = imgSize.width / imgSize.height
        // Normalize aspect ratio into [0, 1] x [0, 1] space:
        // (normW * imgW) / (normH * imgH) = target => normW / normH = target / imgRatio
        let normAspect = target / imgRatio
        let cx = cropRect.midX
        let cy = cropRect.midY

        var nw: CGFloat
        var nh: CGFloat
        if normAspect >= 1.0 {
            // Wider in normalized space -> fit width first
            nw = min(1.0, max(0.2, cropRect.width))
            nh = nw / normAspect
            if nh > 1.0 {
                nh = 1.0
                nw = nh * normAspect
            }
        } else {
            nh = min(1.0, max(0.2, cropRect.height))
            nw = nh * normAspect
            if nw > 1.0 {
                nw = 1.0
                nh = nw / normAspect
            }
        }
        // If current crop was full-frame, maximize the new aspect box to touch edges cleanly
        if cropRect.width > 0.95 && cropRect.height > 0.95 {
            if normAspect >= 1.0 {
                nw = 1.0
                nh = 1.0 / normAspect
            } else {
                nh = 1.0
                nw = 1.0 * normAspect
            }
        }

        let nx = max(0, min(1 - nw, cx - nw / 2))
        let ny = max(0, min(1 - nh, cy - nh / 2))
        withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
            cropRect = CGRect(x: nx, y: ny, width: nw, height: nh)
        }
    }

    // MARK: - Hit-Testing & Drag Math
    private func detectHandle(at pt: CGPoint, box: CGRect) -> CropHandle? {
        let r: CGFloat = 34
        let corners: [(CropHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: box.minX, y: box.minY)),
            (.topRight, CGPoint(x: box.maxX, y: box.minY)),
            (.bottomLeft, CGPoint(x: box.minX, y: box.maxY)),
            (.bottomRight, CGPoint(x: box.maxX, y: box.maxY))
        ]
        if let best = corners.min(by: { hypot(pt.x - $0.1.x, pt.y - $0.1.y) < hypot(pt.x - $1.1.x, pt.y - $1.1.y) }),
           hypot(pt.x - best.1.x, pt.y - best.1.y) <= r {
            return best.0
        }

        let edgeR: CGFloat = 28
        if abs(pt.y - box.minY) <= edgeR && pt.x >= box.minX - edgeR && pt.x <= box.maxX + edgeR { return .top }
        if abs(pt.y - box.maxY) <= edgeR && pt.x >= box.minX - edgeR && pt.x <= box.maxX + edgeR { return .bottom }
        if abs(pt.x - box.minX) <= edgeR && pt.y >= box.minY - edgeR && pt.y <= box.maxY + edgeR { return .left }
        if abs(pt.x - box.maxX) <= edgeR && pt.y >= box.minY - edgeR && pt.y <= box.maxY + edgeR { return .right }

        if box.insetBy(dx: -10, dy: -10).contains(pt) {
            return .move
        }
        return nil
    }

    private func handleDragChanged(_ val: DragGesture.Value, dispSize: CGSize, imgSize: CGSize) {
        guard dispSize.width > 0, dispSize.height > 0 else { return }

        if dragStartRect == nil {
            let startBox = CGRect(
                x: cropRect.minX * dispSize.width,
                y: cropRect.minY * dispSize.height,
                width: cropRect.width * dispSize.width,
                height: cropRect.height * dispSize.height
            )
            guard let h = detectHandle(at: val.startLocation, box: startBox) else { return }
            dragStartRect = cropRect
            activeHandle = h
        }

        guard let s = dragStartRect, let handle = activeHandle else { return }
        let dx = val.translation.width / dispSize.width
        let dy = val.translation.height / dispSize.height
        let minS: CGFloat = 0.08

        if handle == .move {
            let nx = max(0, min(1 - s.width, s.origin.x + dx))
            let ny = max(0, min(1 - s.height, s.origin.y + dy))
            cropRect = CGRect(x: nx, y: ny, width: s.width, height: s.height)
            return
        }

        var left = s.minX
        var right = s.maxX
        var top = s.minY
        var bottom = s.maxY

        switch handle {
        case .left, .topLeft, .bottomLeft:
            left = max(0, min(right - minS, s.minX + dx))
        case .right, .topRight, .bottomRight:
            right = min(1, max(left + minS, s.maxX + dx))
        default: break
        }
        switch handle {
        case .top, .topLeft, .topRight:
            top = max(0, min(bottom - minS, s.minY + dy))
        case .bottom, .bottomLeft, .bottomRight:
            bottom = min(1, max(top + minS, s.maxY + dy))
        default: break
        }

        // Enforce locked aspect ratio cleanly when a fixed preset is active
        if let targetRatio = selectedRatio.targetRatio(imageSize: imgSize), imgSize.height > 0 {
            let normAspect = targetRatio / (imgSize.width / imgSize.height)
            var w = right - left
            var h = bottom - top

            switch handle {
            case .top, .bottom:
                // Height drives width symmetrically around center X
                let maxHalfW = min(s.midX, 1 - s.midX)
                let maxW = min(1.0, maxHalfW * 2)
                w = min(maxW, h * normAspect)
                h = w / normAspect
                if handle == .top { top = bottom - h } else { bottom = top + h }
                left = max(0, min(1 - w, s.midX - w / 2))
                right = left + w

            case .left, .right:
                // Width drives height symmetrically around center Y
                let maxHalfH = min(s.midY, 1 - s.midY)
                let maxH = min(1.0, maxHalfH * 2)
                h = min(maxH, w / normAspect)
                w = h * normAspect
                if handle == .left { left = right - w } else { right = left + w }
                top = max(0, min(1 - h, s.midY - h / 2))
                bottom = top + h

            case .topLeft:
                let maxW = right
                let maxH = bottom
                w = min(maxW, max(minS, w))
                h = w / normAspect
                if h > maxH { h = maxH; w = h * normAspect }
                if h < minS { h = minS; w = min(maxW, h * normAspect) }
                left = right - w
                top = bottom - h

            case .topRight:
                let maxW = 1 - left
                let maxH = bottom
                w = min(maxW, max(minS, w))
                h = w / normAspect
                if h > maxH { h = maxH; w = h * normAspect }
                if h < minS { h = minS; w = min(maxW, h * normAspect) }
                right = left + w
                top = bottom - h

            case .bottomLeft:
                let maxW = right
                let maxH = 1 - top
                w = min(maxW, max(minS, w))
                h = w / normAspect
                if h > maxH { h = maxH; w = h * normAspect }
                if h < minS { h = minS; w = min(maxW, h * normAspect) }
                left = right - w
                bottom = top + h

            case .bottomRight:
                let maxW = 1 - left
                let maxH = 1 - top
                w = min(maxW, max(minS, w))
                h = w / normAspect
                if h > maxH { h = maxH; w = h * normAspect }
                if h < minS { h = minS; w = min(maxW, h * normAspect) }
                right = left + w
                bottom = top + h

            case .move:
                break
            }
        }

        cropRect = CGRect(
            x: max(0, min(1 - minS, left)),
            y: max(0, min(1 - minS, top)),
            width: max(minS, min(1 - left, right - left)),
            height: max(minS, min(1 - top, bottom - top))
        )
    }

    // MARK: - Full-Resolution Render & Crop (Off-Thread Safe)
    private static func applyTransform(to base: UIImage, rotationSteps: Int, flipH: Bool, flipV: Bool, cropRect: CGRect?) -> UIImage {
        var img = base
        if rotationSteps != 0 {
            img = img.rotatedByDegrees(CGFloat(rotationSteps * 90))
        }
        if flipH || flipV {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            format.opaque = false
            let r = UIGraphicsImageRenderer(size: img.size, format: format)
            img = r.image { ctx in
                let cg = ctx.cgContext
                cg.translateBy(x: img.size.width / 2, y: img.size.height / 2)
                cg.scaleBy(x: flipH ? -1 : 1, y: flipV ? -1 : 1)
                img.draw(in: CGRect(x: -img.size.width / 2, y: -img.size.height / 2, width: img.size.width, height: img.size.height))
            }
        }
        if let cropRect = cropRect, let cgImg = img.cgImage {
            let w = CGFloat(cgImg.width)
            let h = CGFloat(cgImg.height)
            let rect = CGRect(
                x: max(0, cropRect.minX * w),
                y: max(0, cropRect.minY * h),
                width: max(1, min(w - cropRect.minX * w, cropRect.width * w)),
                height: max(1, min(h - cropRect.minY * h, cropRect.height * h))
            ).integral
            if let cropped = cgImg.cropping(to: rect) {
                return UIImage(cgImage: cropped, scale: 1, orientation: .up)
            }
        }
        return img
    }
}

private struct CropCheckerboardView: View {
    let squareSize: CGFloat = 10
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.16)))
            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            let light = Color(white: 0.25)
            for r in 0..<rows {
                for c in 0..<cols where (r + c).isMultiple(of: 2) {
                    ctx.fill(
                        Path(CGRect(x: CGFloat(c) * squareSize, y: CGFloat(r) * squareSize, width: squareSize, height: squareSize)),
                        with: .color(light)
                    )
                }
            }
        }
    }
}

private struct CropCornerBrackets: View {
    let box: CGRect

    var body: some View {
        let len: CGFloat = min(22, min(box.width, box.height) * 0.35)
        let edgeLen: CGFloat = min(24, min(box.width, box.height) * 0.3)

        Path { p in
            // Top-left L
            p.move(to: CGPoint(x: box.minX, y: box.minY + len))
            p.addLine(to: CGPoint(x: box.minX, y: box.minY))
            p.addLine(to: CGPoint(x: box.minX + len, y: box.minY))
            // Top-right L
            p.move(to: CGPoint(x: box.maxX - len, y: box.minY))
            p.addLine(to: CGPoint(x: box.maxX, y: box.minY))
            p.addLine(to: CGPoint(x: box.maxX, y: box.minY + len))
            // Bottom-left L
            p.move(to: CGPoint(x: box.minX, y: box.maxY - len))
            p.addLine(to: CGPoint(x: box.minX, y: box.maxY))
            p.addLine(to: CGPoint(x: box.minX + len, y: box.maxY))
            // Bottom-right L
            p.move(to: CGPoint(x: box.maxX - len, y: box.maxY))
            p.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
            p.addLine(to: CGPoint(x: box.maxX, y: box.maxY - len))

            // Mid-edge grips (top, bottom, left, right)
            p.move(to: CGPoint(x: box.midX - edgeLen / 2, y: box.minY))
            p.addLine(to: CGPoint(x: box.midX + edgeLen / 2, y: box.minY))
            p.move(to: CGPoint(x: box.midX - edgeLen / 2, y: box.maxY))
            p.addLine(to: CGPoint(x: box.midX + edgeLen / 2, y: box.maxY))
            p.move(to: CGPoint(x: box.minX, y: box.midY - edgeLen / 2))
            p.addLine(to: CGPoint(x: box.minX, y: box.midY + edgeLen / 2))
            p.move(to: CGPoint(x: box.maxX, y: box.midY - edgeLen / 2))
            p.addLine(to: CGPoint(x: box.maxX, y: box.midY + edgeLen / 2))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
        .shadow(color: .black.opacity(0.65), radius: 3, x: 0, y: 1)
    }
}
