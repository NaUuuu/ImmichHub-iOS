import SwiftUI
import UIKit
import VisionKit

/// Native UIKit UIScrollView photo canvas with built-in Apple VisionKit Live Text (OCR).
/// Supports simultaneous 2-finger pinch + pan, 1-finger inertial pan, tap-point double-tap zoom,
/// automatic multi-language text recognition, direct long-press text selection & copy,
/// and 1x swipe prev/next/dismiss without interfering with text selection.
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage?
    let assetKey: String
    let visualRotation: Double
    let highlightLiveText: Bool
    let onLiveTextAnalyzed: (String) -> Void
    let onSingleTap: () -> Void
    let onSwipeLeft: () -> Void
    let onSwipeRight: () -> Void
    let onSwipeDown: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ZoomContainerView {
        let view = ZoomContainerView()
        view.coordinator = context.coordinator
        context.coordinator.container = view
        view.setupGestures(coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: ZoomContainerView, context: Context) {
        context.coordinator.parent = self
        let assetChanged = (uiView.currentAssetKey != assetKey)
        uiView.currentAssetKey = assetKey
        uiView.setImage(image, assetKey: assetKey, resetZoom: assetChanged)
        uiView.setVisualRotation(visualRotation)
        uiView.setLiveTextHighlighted(highlightLiveText)
    }

    final class ZoomContainerView: UIView, UIScrollViewDelegate {
        let scrollView = UIScrollView()
        let imageView = UIImageView()
        weak var coordinator: Coordinator?
        var currentAssetKey: String = ""
        private var lastBoundsSize: CGSize = .zero

        // Apple VisionKit Live Text (iOS 16+ Neural Engine multi-language OCR)
        private var liveTextInteraction: ImageAnalysisInteraction?
        private var liveTextAnalyzer: ImageAnalyzer?
        private var liveTextTask: Task<Void, Never>?
        private var lastAnalyzedSignature: String = ""

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true

            scrollView.backgroundColor = .clear
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.bounces = true
            scrollView.bouncesZoom = true
            scrollView.alwaysBounceVertical = false
            scrollView.alwaysBounceHorizontal = false
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 8.0
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.decelerationRate = .fast
            scrollView.delegate = self

            imageView.contentMode = .scaleAspectFit
            imageView.backgroundColor = .clear
            imageView.isUserInteractionEnabled = true

            if ImageAnalyzer.isSupported {
                let analyzer = ImageAnalyzer()
                let interaction = ImageAnalysisInteraction()
                // .automatic enables direct long-press text selection, copy, translate, lookup, and QR/URL detection
                interaction.preferredInteractionTypes = .automatic
                // Keep VisionKit's own floating corner button hidden so it never overlaps our iOS 27 Liquid Glass HUD
                interaction.isSupplementaryInterfaceHidden = true
                imageView.addInteraction(interaction)
                self.liveTextAnalyzer = analyzer
                self.liveTextInteraction = interaction
            }

            scrollView.addSubview(imageView)
            addSubview(scrollView)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            liveTextTask?.cancel()
        }

        var hasActiveTextSelection: Bool {
            liveTextInteraction?.hasActiveTextSelection ?? false
        }

        func hasInteractiveText(at pointInScrollView: CGPoint) -> Bool {
            guard let interaction = liveTextInteraction else { return false }
            let ptInImg = scrollView.convert(pointInScrollView, to: imageView)
            return interaction.hasInteractiveItem(at: ptInImg)
        }

        func setLiveTextHighlighted(_ highlighted: Bool) {
            guard let interaction = liveTextInteraction else { return }
            if interaction.selectableItemsHighlighted != highlighted {
                interaction.selectableItemsHighlighted = highlighted
            }
        }

        func setupGestures(coordinator: Coordinator) {
            let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = coordinator
            scrollView.addGestureRecognizer(doubleTap)

            let singleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = coordinator
            scrollView.addGestureRecognizer(singleTap)

            let swipeLeft = UISwipeGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSwipe(_:)))
            swipeLeft.direction = .left
            swipeLeft.delegate = coordinator
            scrollView.addGestureRecognizer(swipeLeft)

            let swipeRight = UISwipeGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSwipe(_:)))
            swipeRight.direction = .right
            swipeRight.delegate = coordinator
            scrollView.addGestureRecognizer(swipeRight)

            let swipeDown = UISwipeGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSwipe(_:)))
            swipeDown.direction = .down
            swipeDown.delegate = coordinator
            scrollView.addGestureRecognizer(swipeDown)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size.width > 0 && bounds.size.height > 0 else { return }
            scrollView.frame = bounds
            if bounds.size != lastBoundsSize {
                lastBoundsSize = bounds.size
                relayoutImage(resetZoom: true)
            }
        }

        func setImage(_ img: UIImage?, assetKey: String, resetZoom: Bool) {
            let oldSize = imageView.image?.size ?? .zero
            let newSize = img?.size ?? .zero
            imageView.image = img

            if resetZoom {
                relayoutImage(resetZoom: true)
                liveTextInteraction?.analysis = nil
                liveTextInteraction?.selectableItemsHighlighted = false
                lastAnalyzedSignature = ""
            } else if oldSize == .zero && newSize != .zero {
                relayoutImage(resetZoom: true)
            } else if newSize != .zero {
                let oldAspect = oldSize.height > 0 ? (oldSize.width / oldSize.height) : 0
                let newAspect = newSize.height > 0 ? (newSize.width / newSize.height) : 0
                if abs(oldAspect - newAspect) > 0.05 {
                    relayoutImage(resetZoom: false)
                }
            }

            // Trigger automatic on-device VisionKit OCR only on sharp preview/original images (skip tiny placeholder thumbs!)
            if let img = img {
                let pxW = Int(img.size.width * img.scale)
                let pxH = Int(img.size.height * img.scale)
                if max(pxW, pxH) >= 550 {
                    let sig = "\(assetKey)|\(pxW)x\(pxH)"
                    if sig != lastAnalyzedSignature {
                        lastAnalyzedSignature = sig
                        runLiveTextAnalysis(on: img, expectedSignature: sig)
                    }
                }
            } else {
                liveTextTask?.cancel()
                liveTextInteraction?.analysis = nil
                lastAnalyzedSignature = ""
            }
        }

        private func runLiveTextAnalysis(on image: UIImage, expectedSignature: String) {
            guard let analyzer = liveTextAnalyzer, let interaction = liveTextInteraction else { return }
            liveTextTask?.cancel()
            liveTextTask = Task { [weak self] in
                // Debounce OCR by 450ms so rapid 2/sec photo screening never burns Neural Engine/CPU on skipped photos
                try? await Task.sleep(nanoseconds: 450_000_000)
                if Task.isCancelled { return }
                let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
                do {
                    let analysis = try await analyzer.analyze(image, configuration: config)
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard let self, self.lastAnalyzedSignature == expectedSignature else { return }
                        interaction.analysis = analysis
                        interaction.preferredInteractionTypes = .automatic
                        let text = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.coordinator?.parent.onLiveTextAnalyzed(text)
                    }
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run {
                            self?.coordinator?.parent.onLiveTextAnalyzed("")
                        }
                    }
                }
            }
        }

        func setVisualRotation(_ degrees: Double) {
            let rad = CGFloat(degrees * .pi / 180.0)
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.4) {
                self.scrollView.transform = degrees == 0 ? .identity : CGAffineTransform(rotationAngle: rad).scaledBy(x: 0.88, y: 0.88)
            }
        }

        private func relayoutImage(resetZoom: Bool) {
            guard bounds.size.width > 0, bounds.size.height > 0 else { return }
            let prevZoom = scrollView.zoomScale
            if resetZoom {
                scrollView.setZoomScale(1.0, animated: false)
            }

            let fittedSize: CGSize
            if let img = imageView.image, img.size.width > 0, img.size.height > 0 {
                let scaleW = bounds.size.width / img.size.width
                let scaleH = bounds.size.height / img.size.height
                let fitScale = min(scaleW, scaleH)
                fittedSize = CGSize(width: img.size.width * fitScale, height: img.size.height * fitScale)
            } else {
                fittedSize = bounds.size
            }

            let scaleToRestore = resetZoom ? 1.0 : prevZoom
            scrollView.setZoomScale(1.0, animated: false)
            imageView.frame = CGRect(origin: .zero, size: fittedSize)
            scrollView.contentSize = fittedSize
            if scaleToRestore > 1.0 {
                scrollView.setZoomScale(scaleToRestore, animated: false)
            }
            centerImageView()
        }

        func centerImageView() {
            let boundsSize = scrollView.bounds.size
            let contentSize = scrollView.contentSize
            let offsetX = max(0, (boundsSize.width - contentSize.width) * 0.5)
            let offsetY = max(0, (boundsSize.height - contentSize.height) * 0.5)
            imageView.center = CGPoint(
                x: contentSize.width * 0.5 + offsetX,
                y: contentSize.height * 0.5 + offsetY
            )
        }

        // MARK: - UIScrollViewDelegate
        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImageView()
            let zoomed = scrollView.zoomScale > 1.02
            scrollView.alwaysBounceHorizontal = zoomed
            scrollView.alwaysBounceVertical = zoomed
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ZoomablePhotoView
        weak var container: ZoomContainerView?

        init(parent: ZoomablePhotoView) {
            self.parent = parent
        }

        @objc func handleSingleTap(_ gr: UITapGestureRecognizer) {
            guard let c = container else { return }
            // Do not hide HUD while user is actively selecting or tapping detected Live Text / QR links
            let pt = gr.location(in: c.scrollView)
            if c.hasActiveTextSelection || c.hasInteractiveText(at: pt) {
                return
            }
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard let c = container, !c.hasActiveTextSelection else { return }
            let sv = c.scrollView
            if sv.zoomScale > 1.05 {
                sv.setZoomScale(1.0, animated: true)
            } else {
                let targetScale: CGFloat = 2.8
                let pt = gr.location(in: c.imageView)
                let w = sv.bounds.size.width / targetScale
                let h = sv.bounds.size.height / targetScale
                let rect = CGRect(x: pt.x - w / 2, y: pt.y - h / 2, width: w, height: h)
                sv.zoom(to: rect, animated: true)
            }
        }

        @objc func handleSwipe(_ gr: UISwipeGestureRecognizer) {
            guard let c = container, c.scrollView.zoomScale <= 1.02, !c.hasActiveTextSelection else { return }
            switch gr.direction {
            case .left:
                parent.onSwipeLeft()
            case .right:
                parent.onSwipeRight()
            case .down:
                parent.onSwipeDown()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let c = container else { return true }
            if gestureRecognizer is UISwipeGestureRecognizer {
                return c.scrollView.zoomScale <= 1.02 && !c.hasActiveTextSelection
            }
            if let tap = gestureRecognizer as? UITapGestureRecognizer {
                let pt = tap.location(in: c.scrollView)
                if c.hasActiveTextSelection || c.hasInteractiveText(at: pt) {
                    return false
                }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UISwipeGestureRecognizer {
                guard let c = container else { return false }
                return c.scrollView.zoomScale <= 1.02 && !c.hasActiveTextSelection
            }
            return false
        }
    }
}
