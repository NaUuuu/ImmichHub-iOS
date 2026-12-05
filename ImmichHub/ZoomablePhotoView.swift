import SwiftUI
import UIKit

/// Native UIKit UIScrollView photo canvas providing Apple Photos-grade simultaneous
/// 2-finger pinch-to-zoom + 2-finger pan, 1-finger inertial pan when zoomed,
/// tap-point double-tap zoom, single-tap HUD toggle, and 1x swipe prev/next/dismiss.
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage?
    let assetKey: String
    let visualRotation: Double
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
        uiView.setImage(image, resetZoom: assetChanged)
        uiView.setVisualRotation(visualRotation)
    }

    final class ZoomContainerView: UIView, UIScrollViewDelegate {
        let scrollView = UIScrollView()
        let imageView = UIImageView()
        weak var coordinator: Coordinator?
        var currentAssetKey: String = ""
        private var lastBoundsSize: CGSize = .zero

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

            scrollView.addSubview(imageView)
            addSubview(scrollView)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func setupGestures(coordinator: Coordinator) {
            let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            scrollView.addGestureRecognizer(doubleTap)

            let singleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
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

        func setImage(_ img: UIImage?, resetZoom: Bool) {
            let oldSize = imageView.image?.size ?? .zero
            let newSize = img?.size ?? .zero
            imageView.image = img
            // Only reset zoom when switching to a different asset (NOT when upgrading thumb -> original of same asset!)
            if resetZoom {
                relayoutImage(resetZoom: true)
            } else if oldSize == .zero && newSize != .zero {
                relayoutImage(resetZoom: true)
            } else if newSize != .zero {
                // Keep current zoom & pan while swapping in higher-res original!
                let oldAspect = oldSize.height > 0 ? (oldSize.width / oldSize.height) : 0
                let newAspect = newSize.height > 0 ? (newSize.width / newSize.height) : 0
                if abs(oldAspect - newAspect) > 0.05 {
                    relayoutImage(resetZoom: false)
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
            // Allow smooth panning in both axes whenever zoomed in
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
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard let c = container else { return }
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
            guard let c = container, c.scrollView.zoomScale <= 1.02 else { return }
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

        // Only allow 1x swipe gestures when NOT zoomed in so zoomed panning is never hijacked
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let c = container else { return true }
            if gestureRecognizer is UISwipeGestureRecognizer {
                return c.scrollView.zoomScale <= 1.02
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UISwipeGestureRecognizer {
                return (container?.scrollView.zoomScale ?? 1.0) <= 1.02
            }
            return false
        }
    }
}
