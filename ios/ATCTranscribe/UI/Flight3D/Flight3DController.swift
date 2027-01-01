import Combine
import Foundation
import QuartzCore
import UIKit

/// The text labels of the frame on screen, published on their own.
///
/// They are kept out of `Flight3DController` so that a label moving by a point re-draws the label canvas
/// and nothing else: the strip, the status rows and the side buttons observe the controller and would
/// otherwise be re-evaluated many times a second while the aircraft turns.
@MainActor final class Flight3DLabelStore: ObservableObject {

    @Published private(set) var labels: [Flight3DLabel] = []

    /// Publishes only a real change. Most frames move no label, and an assignment of an equal array would
    /// still re-draw the canvas.
    func set(_ new: [Flight3DLabel]) {
        assert(new.count <= Flight3DLimits.maxLabels, "the layout never places more labels than the cap")
        guard new != labels else { return }
        labels = new
    }
}

/// The working state of the Flight 3D view: it decides WHEN something happens and nothing about what is drawn.
///
/// The model tells it that something changed (`update`), the Metal view tells it the size and the pilot's
/// drag, and a display link it owns asks once per screen refresh whether a frame is due. What the frame
/// contains is the core's business (`Flight3DEngine`), what the app's values mean is the bridge's
/// (`Flight3DBridge`), and how a frame reaches the screen is the renderer's.
///
/// **One instance, outliving every view.** The 3D view is unmounted whenever the chart is shown and made
/// again on the way back, and the camera the pilot chose must survive that; so does the latch that
/// switches the feature off for the rest of the run when the renderer cannot be made.
///
/// **It draws nothing while nothing changes.** The display link is paused except while a frame is due.
/// Every path that changes the picture ends in `wake()`, and a path that forgets to is a picture that stops
/// without saying so.
///
/// ⚠️ Nothing here may publish during a SwiftUI view update. `attach`, `update`, `setInsets`,
/// `viewportChanged` and `detach` are all called from inside one (making, updating, laying out or
/// dismantling the hosted view), so they touch only unpublished state. Publication happens in the display
/// link's tick, in the screen's timer, in a button or gesture callback, or after a hop.
///
/// It never observes the model. It reads the thermal flag and the render counter through a weak reference
/// when it needs them, and otherwise sees only what `update` hands it.
@MainActor final class Flight3DController: NSObject, ObservableObject {

    static let shared = Flight3DController()

    /// The scene builder's OWN terrain reader. The app-wide reader is main-actor only by convention, and
    /// the build reads more than twenty thousand cells off the main thread; a second consumer faulting the
    /// same mapping from another thread is the bug that convention exists to prevent.
    nonisolated(unsafe) static let terrain = TerrainElevation()

    let labelStore = Flight3DLabelStore()

    @Published private(set) var status = Flight3DStatus.initial
    /// What the screen covers the picture with: the engine's own cover, or "not updating" from the watchdog.
    @Published private(set) var cover = Flight3DCover.waitingForPosition
    /// Mirrors of the camera for the side buttons. The engine, and so the camera, lives as long as this
    /// object, so they cannot go stale while the view is away.
    @Published private(set) var cameraMode = Flight3DCameraMode.chase
    @Published private(set) var rangeNm = Flight3DLimits.rangeStepsNm[1]

    /// The renderer failed on this device during this run. Deliberately NOT published: it is set inside a
    /// view update, and the views that read it are re-evaluated by the exit that follows a hop later.
    private(set) var latchedOff = false

    /// The device is hot and the picture is being drawn cheaply. The Metal view reads it when it lays out,
    /// to halve its pixel budget.
    var isSlow: Bool { phase == .slowed }

    /// The one clock of the feature, in seconds. Tests replace it.
    var clock: @MainActor () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }

    /// Test seam: how often the model has been converted into core inputs. An unchanged model must cost a
    /// compare and no conversion, and only a count can show that.
    private(set) var conversionCount = 0

    private var engine = Flight3DEngine()
    private var pacer = Flight3DPacer()
    private var governor = Flight3DThermalGovernor()
    private var phase = Flight3DThermalPhase.normal
    /// The ONE frame, composed in place and handed to the renderer by reference to this object. A frame
    /// made per tick would allocate its arrays thirty times a second.
    private var frame = Flight3DFrame()
    private var labels: [Flight3DLabel] = []
    private var viewport = Flight3DViewport(widthPt: 0, heightPt: 0, scale: 1, topInsetPt: 0, bottomInsetPt: 0)

    private weak var view: Flight3DMetalView?
    private weak var model: AppModel?
    private var link: CADisplayLink?
    private var wakeTimer: Timer?
    private var buildTask: Task<Void, Never>?
    private var primeTask: Task<Void, Never>?
    /// Counts attachments and detachments. A scene build carries the value it started under, and a result
    /// that comes back under another is from a view that is gone.
    private var attachment = 0
    /// The size of the bundled airspace table; nil until it has been read once, off the main thread.
    private var airspaceCount: Int?

    private var lastSourceKey: Flight3DSourceKey?
    private var lastInputs: Flight3DInputs?
    private var lastFeed: Flight3DFeed?
    private var lastInputChangeAtS: TimeInterval?
    private var lastPresentedAtS: TimeInterval?
    private var buildPendingSinceS: TimeInterval?
    private var presentedCount = 0
    private var stalled = false

    /// A wake timer is never set closer than this: a timer due at once would only spin the run loop.
    private static let minWakeDelayS = 0.05

    private override init() {
        super.init()
        labels.reserveCapacity(Flight3DLimits.maxLabels)
    }

    // MARK: - Attachment

    /// Takes over a freshly made Metal view. Called from inside `makeUIView`, so it publishes nothing until
    /// the hop at its end.
    ///
    /// Every attachment starts from "no scene" and a cool device: the engine kept its camera, its position
    /// filter and its traffic, but the buffers of the last scene went with the last renderer.
    func attach(view: Flight3DMetalView, model: AppModel) {
        if let old = self.view {
            detach(view: old)
        } else if link != nil {
            stopRunning()                            // a view that went away without a teardown left its link behind
        }
        assert(link == nil && buildTask == nil, "nothing of an earlier attachment is left running")
        self.view = view
        self.model = model
        view.controller = self
        attachment += 1
        governor.reset()
        phase = .normal
        pacer = Flight3DPacer()
        stalled = false
        view.renderer.pendingFrame = { [weak self] in self?.frame }
        view.renderer.onPresented = { [weak self] in self?.framePresented() }
        startLink()
        primeAirspaceIfNeeded()
        view.setActive(false)
        wake()
        // The hosted view is being made inside a view update: what the screen shows is published a hop later.
        Task { @MainActor [weak self] in
            self?.labelStore.set([])
            self?.publishStatus()
        }
        assert(self.view === view && link != nil, "the view is attached and its display link exists")
    }

    /// Lets go of `view`, and does nothing unless it is the attached one: SwiftUI does not promise to
    /// dismantle an old view before it makes the replacement, and a late teardown must not take the new
    /// view's attachment with it.
    ///
    /// It publishes nothing (it runs inside SwiftUI's teardown); the next `attach` publishes the fresh
    /// status after its hop.
    ///
    /// ⚠️ The display link must be invalidated here: a display link retains its target, and a paused one
    /// still does.
    func detach(view: Flight3DMetalView) {
        guard view === self.view else { return }
        view.renderer.pendingFrame = nil
        view.renderer.onPresented = nil
        view.controller = nil
        self.view = nil
        stopRunning()
        assert(self.view == nil && link == nil && buildTask == nil, "a detached controller runs nothing")
        assert(engine.scene == nil, "the scene went with the renderer that held its buffers")
    }

    /// Stops everything that belongs to one attachment. The attachment count moves on, so a build that is
    /// already past its cancellation check comes back under an old token and is discarded. The keys are
    /// forgotten, so the first `update` of the next attachment ingests again; the engine keeps its camera,
    /// its position filter and its traffic.
    private func stopRunning() {
        link?.invalidate()
        link = nil
        wakeTimer?.invalidate()
        wakeTimer = nil
        buildTask?.cancel()
        buildTask = nil
        // The priming task is left to finish: what it reads is the same for every attachment.
        attachment += 1
        engine.dropScene()
        lastSourceKey = nil
        lastInputs = nil
        buildPendingSinceS = nil
        lastInputChangeAtS = nil
        lastPresentedAtS = nil
        stalled = false
    }

    /// The renderer cannot be made, or the first scene cannot be put on the GPU. The feature is switched
    /// off for the rest of the run at once, so that the views being evaluated right now already find it
    /// unavailable; leaving the 3D view and saying why is a publication and follows a hop later.
    func rendererFailed(model: AppModel?) {
        latchedOff = true
        Task { @MainActor in model?.exitFlight3D(say: Flight3DWording.cannotStart, tone: .warn) }
    }

    private func startLink() {
        assert(link == nil, "one display link at a time")
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(Flight3DLimits.fpsSlow),
                                                        maximum: Float(Flight3DLimits.fpsFast),
                                                        preferred: Float(Flight3DLimits.fpsFast))
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        self.link = link
    }

    /// Reads the bundled airspace table once, off the main thread. The first read decodes 1.4 MB of JSON;
    /// no scene is asked for on the main thread until it has returned, so that decode never lands there.
    private func primeAirspaceIfNeeded() {
        guard airspaceCount == nil, primeTask == nil else { return }
        primeTask = Task.detached(priority: .utility) {
            let count = NavDatabase.airspaceCount
            await MainActor.run { Flight3DController.shared.finishPriming(count) }
        }
    }

    /// The table is in memory. The source key is forgotten so that the inputs are converted again with the
    /// table's size in them, and the scene that was waiting for the table is asked for.
    ///
    /// ⚠️ With no view attached it only records the count. A build started now would finish under a later
    /// attachment's token, be discarded, and leave `buildTask` set for good: no scene would ever be built again.
    private func finishPriming(_ count: Int) {
        assert(count >= 0, "a table has no negative size")
        airspaceCount = max(count, 0)
        primeTask = nil
        lastSourceKey = nil
        guard view != nil else { return }
        if let model, let feed = lastFeed { update(model: model, feed: feed) }
        startBuildIfNeeded()
        wake()
    }

    // MARK: - Inputs

    /// The controller's only feed: called on every model publish, from `updateUIView`. Publishes nothing.
    ///
    /// An unchanged model costs the one compare of the source key. Only when the key differs is the model
    /// converted, and only when the converted inputs differ is anything ingested or drawn.
    func update(model: AppModel, feed: Flight3DFeed) {
        self.model = model
        let key = Flight3DBridge.sourceKey(model: model, feed: feed, airspaceCount: airspaceCount)
        guard key != lastSourceKey else { return }
        lastSourceKey = key
        lastFeed = feed
        let now = clock()
        assert(now.isFinite, "the clock is a number")
        let inputs = Flight3DBridge.inputs(model: model, feed: feed, airspaceCount: airspaceCount, nowS: now)
        conversionCount &+= 1
        guard inputs != lastInputs else { return }
        lastInputs = inputs
        engine.ingest(inputs, nowS: now)
        lastInputChangeAtS = now
        wake()
        startBuildIfNeeded()
    }

    /// The opaque chrome over and under the picture. The camera frames the band between them.
    func setInsets(topPt: Double, bottomPt: Double) {
        assert(topPt.isFinite && bottomPt.isFinite, "an inset is a number")
        let top = topPt.isFinite ? max(topPt, 0) : 0
        let bottom = bottomPt.isFinite ? max(bottomPt, 0) : 0
        guard top != viewport.topInsetPt || bottom != viewport.bottomInsetPt else { return }
        viewport.topInsetPt = top
        viewport.bottomInsetPt = bottom
        wake()
    }

    /// The size of the Metal view and the drawable scale its pixel budget chose. A view with no size yet
    /// is normal: nothing is composed for it, and the call that reports its real size wakes the link.
    func viewportChanged(widthPt: Double, heightPt: Double, scale: Double) {
        assert(widthPt.isFinite && heightPt.isFinite && scale.isFinite, "a view's size is a number")
        let width = widthPt.isFinite ? max(widthPt, 0) : 0
        let height = heightPt.isFinite ? max(heightPt, 0) : 0
        let pixelsPerPt = scale.isFinite ? max(scale, 1) : 1
        guard width != viewport.widthPt || height != viewport.heightPt || pixelsPerPt != viewport.scale else { return }
        viewport.widthPt = width
        viewport.heightPt = height
        viewport.scale = pixelsPerPt
        wake()
    }

    // MARK: - Camera commands

    func drag(dxPt: Double, dyPt: Double) {
        assert(dxPt.isFinite && dyPt.isFinite, "a drag is a number of points")
        guard dxPt.isFinite, dyPt.isFinite else { return }
        engine.camera.drag(dxPt: dxPt, dyPt: dyPt, nowS: clock())
        pacer.noteTouch(active: true)
        wake()
    }

    func endDrag() {
        engine.camera.endDrag(nowS: clock())
        pacer.noteTouch(active: false)
        wake()
    }

    func toggleCameraMode() {
        engine.camera.toggleMode()
        publishCamera()
        wake()
    }

    func cycleRange() {
        engine.camera.cycleRange()
        publishCamera()
        wake()
    }

    // MARK: - Watchdog and heat

    /// The screen's once-a-second timer. It also runs the heat check, so the "slowed" line and the exit
    /// after three hot minutes do not depend on frames being drawn: a parked aircraft with unchanging
    /// inputs has a paused display link.
    func checkWatchdog(nowS: TimeInterval) {
        assert(nowS.isFinite, "the clock is a number")
        guard nowS.isFinite else { return }
        updateThermal(nowS: nowS)
        stalled = Flight3DWatchdog.isStalled(nowS: nowS, lastInputChangeAtS: lastInputChangeAtS,
                                             lastPresentedAtS: lastPresentedAtS,
                                             buildPendingSinceS: buildPendingSinceS,
                                             framesExpected: engine.scene != nil)
        publishStatus()
    }

    /// Follows the device's heat. Hot: the picture is drawn slowly and cheaply from this moment (the pacer
    /// slows, and a layout pass brings the halved pixel budget to the Metal view). Still hot after the
    /// dwell: the 3D view is left for the chart, with the reason said.
    private func updateThermal(nowS: TimeInterval) {
        guard let model else { return }
        let next = governor.update(thermalSerious: model.thermalSerious, nowS: nowS)
        guard next != phase else { return }
        phase = next
        if next == .exit {
            Task { @MainActor in model.exitFlight3D(say: Flight3DWording.hot, tone: .warn) }
            return
        }
        pacer.setSlow(next == .slowed)
        view?.setNeedsLayout()
        wake()
    }

    // MARK: - Scene builds

    /// Starts the one build that may run at a time, when the engine needs a scene it does not have. The
    /// request is gathered here, on the main thread, from the model; the terrain read and the meshing
    /// then run detached on values only.
    ///
    /// ⚠️ Never without an attached view (see `finishPriming`), and never before the airspace table has
    /// been read once: the request filters that table, and the first touch of it must not be on this thread.
    private func startBuildIfNeeded() {
        let now = clock()
        guard buildTask == nil, view != nil, airspaceCount != nil, let model, let feed = lastFeed,
              let need = engine.sceneNeed(nowS: now) else { return }
        let request = Flight3DBridge.sceneRequest(need: need, model: model, feed: feed, terrain: Self.terrain)
        let token = attachment
        assert(request.epoch == need.epoch, "the request is for the scene the engine asked for")
        buildPendingSinceS = now
        buildTask = Task.detached(priority: .utility) {
            let window = Flight3DBridge.terrainWindow(plan: request.plan, terrain: Flight3DController.terrain)
            let scene = Flight3DSceneBuilder.build(request, window: window)
            guard !Task.isCancelled else { return }
            await MainActor.run { Flight3DController.shared.finishBuild(scene, token: token) }
        }
    }

    /// A build came back. One from an earlier attachment is discarded silently: leaving the 3D view during
    /// the first build is not a failure. Otherwise the scene goes to the GPU FIRST and to the engine second,
    /// so the engine never composes a frame for meshes the renderer does not hold.
    ///
    /// A failed upload with a scene already on screen keeps that scene; the next `update` asks again. With
    /// nothing on screen there is nothing to fall back to, and the feature is switched off.
    ///
    /// Not private, so that a test can deliver a late build by hand.
    func finishBuild(_ scene: Flight3DStaticScene, token: Int) {
        guard token == attachment, let view else { return }
        buildTask = nil
        buildPendingSinceS = nil
        if view.renderer.upload(scene) {
            engine.adopt(scene)
            view.setActive(true)
            wake()
            startBuildIfNeeded()                     // a newer need may have arrived while this one was built
        } else if engine.scene == nil {
            rendererFailed(model: model)
        }
    }

    // MARK: - Frames

    /// Every path that changes the picture ends here. The next tick then finds a frame due.
    private func wake() {
        pacer.noteDirty()
        link?.isPaused = false
    }

    @objc private func tick(_ link: CADisplayLink) {
        step()
    }

    /// One turn of the display link: the heat check, then whatever the pacer says is due.
    private func step() {
        let now = clock()
        updateThermal(nowS: now)
        guard phase != .exit, let view else { return }
        switch pacer.tick(nowS: now, nextTimedChangeS: engine.nextTimedChangeS(nowS: now)) {
        case .sleep(let wakeAtS):
            link?.isPaused = true
            scheduleWake(at: wakeAtS, nowS: now)
        case .skip:
            return
        case .draw:
            draw(on: view, nowS: now)
        }
    }

    /// Composes into the one reused frame and asks the view to draw it now.
    ///
    /// Nothing to compose (no scene, no position, a view with no size) is not an error: nothing is due until
    /// the next `wake()`, and the cover says why. A frame that was composed but not presented (no frame
    /// slot free, no drawable) stays due.
    private func draw(on view: Flight3DMetalView, nowS now: TimeInterval) {
        guard engine.compose(nowS: now, viewport: viewport, frame: &frame, labels: &labels) else {
            pacer.noteFrame(.idle, nowS: now)
            publishStatus()
            return
        }
        assert(labels.count <= Flight3DLimits.maxLabels, "compose never places more labels than the cap")
        let before = presentedCount
        view.draw()
        if presentedCount != before {
            pacer.noteFrame(frame.stats, nowS: now)
        } else {
            pacer.noteSkippedFrame()
        }
        labelStore.set(labels)
        publishStatus()
    }

    /// The display link is paused; time alone changes the picture again at `wakeAtS` (a traffic age
    /// step, the camera's return from an orbit). One timer at most.
    private func scheduleWake(at wakeAtS: TimeInterval?, nowS: TimeInterval) {
        wakeTimer?.invalidate()
        wakeTimer = nil
        guard let wakeAtS else { return }
        let delayS = wakeAtS - nowS
        assert(delayS.isFinite, "a wake time is a number")
        guard delayS.isFinite else { return }
        let timer = Timer(timeInterval: max(delayS, Self.minWakeDelayS), repeats: false) { _ in
            Task { @MainActor in Flight3DController.shared.wake() }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeTimer = timer
    }

    /// The renderer's hook: one frame reached the screen.
    private func framePresented() {
        presentedCount &+= 1
        lastPresentedAtS = clock()
        model?.renderMeter.tick()
    }

    // MARK: - Publication

    /// Never called during a view update. The status is published only when the engine says it changed,
    /// so an ordinary frame re-evaluates no view.
    private func publishStatus() {
        if let changed = engine.statusIfChanged(nowS: clock()) { status = changed }
        let next = Flight3DWatchdog.cover(engineCover: status.cover, stalled: stalled)
        if next != cover { cover = next }
    }

    /// The one place that writes the camera mirrors, and only on a change.
    private func publishCamera() {
        if engine.camera.mode != cameraMode { cameraMode = engine.camera.mode }
        if engine.camera.rangeNm != rangeNm { rangeNm = engine.camera.rangeNm }
    }

    // MARK: - Test seams

    /// Test seam: the private state a test has to see. Nothing in the app reads it.
    struct Probe: Equatable {
        var isAttached: Bool
        /// nil when there is no display link.
        var isLinkPaused: Bool?
        var attachment: Int
        var phase: Flight3DThermalPhase
        var isBuilding: Bool
        var isPrimed: Bool
        var hasScene: Bool
    }

    var probe: Probe {
        Probe(isAttached: view != nil, isLinkPaused: link?.isPaused, attachment: attachment, phase: phase,
              isBuilding: buildTask != nil, isPrimed: airspaceCount != nil, hasScene: engine.scene != nil)
    }

    /// Test seam: pauses the display link, as the pacer does when nothing is due, so that a test can show
    /// that a command un-pauses it.
    func pauseLinkForTesting() {
        link?.isPaused = true
    }

    /// Test seam: one turn of the display link at the controller's clock. A test must not depend on the
    /// screen's refresh reaching a view that is on no screen.
    func tickForTesting() {
        step()
    }

    /// Test seam: the state of a fresh launch, except that the airspace table stays read. The controller
    /// is one object for the whole run, and the engine never forgets a position it was given, so without
    /// this a test could not meet "waiting for a position" after any other test had run.
    func resetForTesting() {
        if let view {
            detach(view: view)
        } else if link != nil {
            stopRunning()                            // the test's view is gone; its display link is not
        }
        engine = Flight3DEngine()
        pacer = Flight3DPacer()
        governor = Flight3DThermalGovernor()
        phase = .normal
        viewport = Flight3DViewport(widthPt: 0, heightPt: 0, scale: 1, topInsetPt: 0, bottomInsetPt: 0)
        lastFeed = nil
        model = nil
        presentedCount = 0
        conversionCount = 0
        latchedOff = false
        clock = { Date().timeIntervalSinceReferenceDate }
        labelStore.set([])
        status = .initial
        cover = .waitingForPosition
        publishCamera()
        assert(view == nil && link == nil, "a reset controller is detached and runs no display link")
        assert(engine.scene == nil && !latchedOff, "a reset controller holds no scene and is not latched off")
    }
}
