import MetalKit
import SwiftUI

/// The Metal surface the Flight 3D picture is drawn into.
///
/// **It never draws by itself.** The view is always paused and ignores `setNeedsDisplay`: the controller's
/// display link decides when a frame is due and calls `draw()` explicitly, which is how the view spends
/// nothing while the picture is not changing. That is the one difference from the wind layer's view, which
/// lets `MTKView` run its own 30 Hz loop.
///
/// **It owns its renderer.** `MTKView.delegate` is weak, so something has to hold the renderer for as long
/// as the view lives, and the view is the only object with exactly that lifetime.
///
/// **It reports, it does not decide.** Layout reports the size and the drawable scale the pixel budget
/// chose; a one-finger drag reports its movement. What the camera does with either is the core's business.
final class Flight3DMetalView: MTKView {

    /// The owner of the renderer: `delegate` below is weak.
    let renderer: Flight3DRenderer

    /// Set by the controller's `attach`, cleared by its `detach`. Weak, because the controller is a
    /// singleton that outlives every view.
    weak var controller: Flight3DController?

    /// nil when Metal, the shader library or a pipeline is unavailable; the caller then reports that the
    /// 3D view cannot start rather than showing an empty view. A factory rather than a failable
    /// initialiser because `UIView.init(frame:)` is not failable and cannot be overridden as one.
    static func make(frame: CGRect) -> Flight3DMetalView? {
        let device = MTLCreateSystemDefaultDevice()
        guard let renderer = Flight3DRenderer(device: device) else { return nil }
        let view = Flight3DMetalView(frame: frame, device: device, renderer: renderer)
        guard renderer.buildPipelines(for: view) else { return nil }
        return view
    }

    /// ⚠️ The order matters at both ends. The formats and the sample count are set before `make` builds
    /// the pipelines, which read them from this view; and `delegate` is set last, so the renderer is never
    /// asked to draw into a half-configured view.
    private init(frame: CGRect, device: MTLDevice?, renderer: Flight3DRenderer) {
        assert(Thread.isMainThread, "Flight3DMetalView is made on the main thread")
        self.renderer = renderer
        super.init(frame: frame, device: device)
        colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .depth32Float
        sampleCount = Flight3DLimits.rasterSampleCount
        clearDepth = 1
        isPaused = true
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        framebufferOnly = true
        isOpaque = true
        isHidden = true
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        delegate = renderer
        assert(isPaused && !enableSetNeedsDisplay, "the view draws only when draw() is called")
    }

    required init(coder: NSCoder) { fatalError("Flight3DMetalView is created in code only") }

    /// Shows or hides the picture. Hidden is the state for "nothing to draw yet" (no position, no scene):
    /// nothing is composited and the cover above says why. The view stays paused either way.
    func setActive(_ on: Bool) {
        assert(Thread.isMainThread, "Flight3DMetalView.setActive must run on the main thread")
        assert(isPaused, "Flight3DMetalView is drawn by explicit draw() calls only")
        isHidden = !on
    }

    /// Applies the pixel budget and reports the viewport.
    ///
    /// The drawable is capped at a pixel count rather than at the screen's own scale (a 13-inch tablet at
    /// its native scale is 5.7 million pixels, each held four times over for anti-aliasing), and the cap
    /// halves while the device is hot. The controller calls `setNeedsLayout()` when that changes, which is
    /// what brings the new budget here.
    ///
    /// ⚠️ `contentScaleFactor` is assigned only when it differs: the assignment asks for another layout
    /// pass, and assigning every time would never settle.
    override func layoutSubviews() {
        super.layoutSubviews()
        let widthPt = Double(bounds.width)
        let heightPt = Double(bounds.height)
        assert(widthPt >= 0 && heightPt >= 0, "a view's bounds are never negative")
        let nativeScale = Double(window?.windowScene?.screen.nativeScale ?? 2)
        let scale = CGFloat(Flight3DPixelBudget.contentScale(widthPt: widthPt, heightPt: heightPt,
                                                             nativeScale: nativeScale,
                                                             slow: controller?.isSlow ?? false))
        assert(scale >= 1, "the pixel budget never goes below one pixel a point")
        if abs(contentScaleFactor - scale) > 0.01 { contentScaleFactor = scale }
        controller?.viewportChanged(widthPt: widthPt, heightPt: heightPt, scale: Double(scale))
    }

    /// One finger orbits the camera. The translation is reset after every report, so each call carries
    /// only the movement since the last one and the core can ease from wherever it is.
    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        assert(Thread.isMainThread, "a gesture reports on the main thread")
        assert(recognizer.view === self, "the recogniser belongs to this view")
        switch recognizer.state {
        case .changed:
            let moved = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            controller?.drag(dxPt: Double(moved.x), dyPt: Double(moved.y))
        case .ended, .cancelled, .failed:
            controller?.endDrag()
        default:
            break
        }
    }
}

/// Puts the Metal view into the SwiftUI tree and tells the controller about every model change.
///
/// The hosted view is a plain black container with the Metal view inside it, so that a device that cannot
/// make the renderer still has something to mount while the controller closes the 3D view.
///
/// ⚠️ Nothing here may publish. `makeUIView`, `updateUIView` and `dismantleUIView` all run inside a SwiftUI
/// view update, where a change to an observed value is dropped or worse. Every controller call made below
/// is one that publishes nothing synchronously.
struct Flight3DMetalHost: UIViewRepresentable {

    /// Not read for its own sake: observing the model is what makes `updateUIView` run on every publish,
    /// and that call is the controller's only feed.
    @EnvironmentObject var model: AppModel
    let feed: Flight3DFeed
    let topInsetPt: Double
    let bottomInsetPt: Double

    func makeUIView(context: Context) -> UIView {
        assert(Thread.isMainThread, "SwiftUI makes its views on the main thread")
        let container = UIView(frame: .zero)
        container.backgroundColor = .black
        if let metal = Flight3DMetalView.make(frame: container.bounds) {
            // Without the mask the Metal view keeps the zero frame it was made with and never draws.
            metal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(metal)
            Flight3DController.shared.attach(view: metal, model: model)
        } else {
            Flight3DController.shared.rendererFailed(model: model)
        }
        assert(container.subviews.count <= 1, "the container holds the Metal view and nothing else")
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        Flight3DController.shared.setInsets(topPt: topInsetPt, bottomPt: bottomInsetPt)
        Flight3DController.shared.update(model: model, feed: feed)
    }

    /// Detaches THIS container's Metal view and no other. The controller is a singleton and SwiftUI does
    /// not promise to dismantle an old view before it makes the replacement, so a late teardown must not
    /// take the new view's attachment with it; `detach(view:)` ignores a view that is not the attached one.
    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        if let metal = container.subviews.compactMap({ $0 as? Flight3DMetalView }).first {
            Flight3DController.shared.detach(view: metal)
        }
    }
}
