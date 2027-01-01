#if canImport(Metal)
import Combine
import MetalKit
import UIKit
import XCTest
@testable import ATCTranscribe

/// The controller's timing, with a real Metal view and a clock the test moves by hand.
///
/// The controller decides nothing about the picture, so there is no picture to check here. What it can get
/// wrong is WHEN: a first frame that never comes because nothing woke the display link after the scene was
/// built, a late teardown that takes a new view's attachment with it, a scene built for a view that is gone
/// being treated as a failure, a hot device that is only noticed while frames are being drawn, a model
/// that is converted on every publish. None of these is a compile error, and each was found as a flaw in
/// review of the design.
///
/// Mac-only: the file compiles to nothing where there is no Metal, and each test skips on a machine with
/// no Metal device. The two tests that wait for a frame also skip where the test host gives a Metal view
/// nothing to draw into, because a frame that cannot be presented says nothing about the controller.
@MainActor
final class Flight3DControllerTests: XCTestCase {

    private typealias Support = Flight3DTestSupport

    /// The controller's clock for the length of a test. It starts at the real time, so that the times the
    /// app stamps on its own values stay comparable with it, and moves only when a test moves it.
    private final class FakeClock {
        var nowS: TimeInterval = 0
    }

    /// A count that a callback can add to.
    private final class Tally {
        var count = 0
    }

    private let clock = FakeClock()
    private var windows: [UIWindow] = []
    private var saved: [String: Any?] = [:]
    private static let touched = ["atc.autoPackBag", "atc.map.hazards", "atc.map.tfrs", "atc.alert.convective",
                                  "atc.alert.radarcells"]

    private var controller: Flight3DController { Flight3DController.shared }

    /// A position held where the terrain has relief, with no GPS behind it: the UI tests' case, and the one
    /// with exactly one input.
    private let held = Flight3DFeed(ownship: Coord(lat: 46.60, lon: -121.76), courseDeg: 0, speedKt: nil,
                                    integrity: .unknown, route: [])

    override func setUp() {
        super.setUp()
        AppModel.hazardCacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flight3d-controller-\(UUID().uuidString)")
        for k in Self.touched { saved[k] = UserDefaults.standard.object(forKey: k) }
        for k in Self.touched { UserDefaults.standard.set(false, forKey: k) }        // keep off the network
        controller.resetForTesting()
        clock.nowS = Date().timeIntervalSinceReferenceDate
        controller.clock = { [clock] in clock.nowS }
    }

    override func tearDown() {
        controller.resetForTesting()                 // detaches, and gives the controller its real clock back
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        AppModel.hazardCacheDirectory = nil
        for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) }
        super.tearDown()
    }

    // MARK: - Fixtures

    /// A model on a cool device. The controller reads the heat flag from it, so a test that is not about
    /// heat must not inherit the heat of the machine it runs on.
    private func coolModel() -> AppModel {
        let m = AppModel()
        if m.thermalSerious { m.thermalSerious = false }
        return m
    }

    /// A Metal view in a window of its own, laid out. With a Metal device, a view that cannot be made is a
    /// FAILURE: the shader library or a pipeline did not build.
    private func makeView(_ size: CGSize = CGSize(width: 640, height: 480)) throws -> Flight3DMetalView {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device on this machine") }
        let frame = CGRect(origin: .zero, size: size)
        let view = try XCTUnwrap(Flight3DMetalView.make(frame: frame), "the Metal view or its pipelines did not build")
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        window.windowLevel = .alert + 1
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = frame
        host.view.addSubview(view)
        view.frame = frame
        layOut(view)
        windows.append(window)
        return view
    }

    private func layOut(_ view: Flight3DMetalView) {
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    /// Skips where this test host gives a Metal view no drawable: one direct draw of an empty frame must
    /// reach the renderer's "presented" hook, or no test here can see a frame.
    private func requirePresentation(on view: Flight3DMetalView) throws {
        let presented = Tally()
        view.renderer.onPresented = { presented.count += 1 }
        view.setActive(true)
        view.draw()
        view.setActive(false)
        view.renderer.onPresented = nil
        try XCTSkipUnless(presented.count > 0, "this test host gives a Metal view nothing to draw into")
    }

    /// Lets main-actor hops and the detached scene build land until `done`, for at most `withinS` of real
    /// time. While `ticking`, each turn also moves the clock a tenth of a second and turns the display
    /// link's crank once, so that nothing here depends on the screen refreshing a test window.
    private func eventually(withinS: TimeInterval = 60, ticking: Bool = true, _ done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(withinS)
        while Date() < deadline {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
            if ticking {
                clock.nowS += 0.1
                controller.tickForTesting()
            }
        }
        return done()
    }

    /// Attaches `view`, hands over the one input and waits for the first frame of the first scene.
    private func bringUp(_ view: Flight3DMetalView, _ m: AppModel, file: StaticString = #filePath,
                         line: UInt = #line) async {
        let before = m.renderMeter.count
        controller.attach(view: view, model: m)
        layOut(view)
        controller.update(model: m, feed: held)
        let drawn = await eventually { controller.probe.hasScene && m.renderMeter.count > before }
        XCTAssertTrue(drawn, "no frame followed the first scene: \(controller.probe)", file: file, line: line)
    }

    /// A small scene made by hand, standing for a build that finishes late.
    private func handMadeScene() -> Flight3DStaticScene {
        let plan = Support.plan(centre: F3Coord(latDeg: 46.60, lonDeg: -121.76))
        let request = Flight3DSceneRequest(epoch: 1, plan: plan, volumes: [], route: [], sceneTopM: 6_000, theme: .day,
                                           signature: 1)
        return Flight3DSceneBuilder.build(request, window: Support.syntheticWindow(plan: plan) { _, _ in 500 })
    }

    // MARK: - First frame, and coming back

    func testHeldPositionGetsItsFirstFrameAfterBuild() async throws {
        let view = try makeView()
        try requirePresentation(on: view)
        let m = coolModel()
        let before = m.renderMeter.count
        XCTAssertEqual(controller.cover, .waitingForPosition)

        controller.attach(view: view, model: m)
        layOut(view)
        XCTAssertTrue(view.isHidden, "the view shows nothing before there is a scene to show")
        controller.update(model: m, feed: held)      // the one input there will ever be
        XCTAssertEqual(controller.cover, .waitingForPosition, "an update publishes nothing")
        controller.checkWatchdog(nowS: clock.nowS)
        XCTAssertEqual(controller.cover, .preparing)
        XCTAssertEqual(m.renderMeter.count, before)

        // Nothing else changes from here on. The frame can only come from the wake at the end of the build.
        let drawn = await eventually { controller.probe.hasScene && m.renderMeter.count > before }
        XCTAssertTrue(drawn, "the scene was built and no frame followed it: \(controller.probe)")
        XCTAssertEqual(controller.cover, .none)
        XCTAssertEqual(controller.status.cover, .none)
        XCTAssertNotNil(view.renderer.uploadedEpoch)
        XCTAssertFalse(view.isHidden)
        XCTAssertFalse(controller.latchedOff)
        XCTAssertNil(m.transientMessage)
    }

    func testReattachAfterDetachRebuildsAndDraws() async throws {
        let first = try makeView()
        try requirePresentation(on: first)
        let m = coolModel()
        await bringUp(first, m)
        let firstEpoch = try XCTUnwrap(first.renderer.uploadedEpoch)
        controller.toggleCameraMode()
        controller.cycleRange()
        let mode = controller.cameraMode
        let rangeNm = controller.rangeNm
        XCTAssertEqual(mode, .above)
        XCTAssertNotEqual(rangeNm, Flight3DLimits.rangeStepsNm[1])

        controller.detach(view: first)
        XCTAssertFalse(controller.probe.isAttached)
        XCTAssertNil(controller.probe.isLinkPaused, "a detached controller keeps no display link")
        XCTAssertFalse(controller.probe.hasScene, "the scene went with the renderer that held its buffers")
        XCTAssertFalse(controller.probe.isBuilding)
        XCTAssertNil(first.controller)
        XCTAssertTrue(first.renderer.pendingFrame == nil && first.renderer.onPresented == nil)

        let second = try makeView()
        let before = m.renderMeter.count
        controller.attach(view: second, model: m)
        layOut(second)
        controller.update(model: m, feed: held)
        let drawn = await eventually { second.renderer.uploadedEpoch != nil && m.renderMeter.count > before }
        XCTAssertTrue(drawn, "the new view got no scene or no frame: \(controller.probe)")
        XCTAssertGreaterThan(try XCTUnwrap(second.renderer.uploadedEpoch), firstEpoch,
                             "a frame composed for the old scene must never match the new one")
        XCTAssertEqual(controller.cameraMode, mode, "the camera the pilot chose survives the chart being shown")
        XCTAssertEqual(controller.rangeNm, rangeNm)
        XCTAssertEqual(controller.cover, .none)
        XCTAssertFalse(second.isHidden)
    }

    func testLateDismantleOfOldViewDoesNotDetachNewOne() throws {
        let old = try makeView()
        let new = try makeView()
        let m = coolModel()
        controller.attach(view: old, model: m)
        controller.attach(view: new, model: m)       // the replacement is made before the old view is dismantled
        XCTAssertNil(old.controller, "attaching a new view lets go of the old one")
        XCTAssertTrue(old.renderer.pendingFrame == nil && old.renderer.onPresented == nil)

        let attached = controller.probe
        controller.detach(view: old)                 // and the old view's teardown arrives late
        XCTAssertEqual(controller.probe, attached, "a late teardown of the old view touched the new attachment")
        XCTAssertTrue(controller.probe.isAttached)
        XCTAssertNotNil(controller.probe.isLinkPaused, "the new view still has its display link")
        XCTAssertTrue(new.controller === controller)
        XCTAssertTrue(new.renderer.pendingFrame != nil && new.renderer.onPresented != nil)

        controller.detach(view: new)
        XCTAssertFalse(controller.probe.isAttached)
        XCTAssertNil(controller.probe.isLinkPaused)
    }

    func testBuildFinishingAfterDetachIsDiscardedAndDoesNotLatch() async throws {
        let view = try makeView()
        let m = coolModel()
        m.flight3DActive = true
        controller.attach(view: view, model: m)
        layOut(view)
        controller.update(model: m, feed: held)
        let token = controller.probe.attachment
        controller.detach(view: view)                // the pilot left during the first build
        XCTAssertNotEqual(controller.probe.attachment, token)

        controller.finishBuild(handMadeScene(), token: token)
        XCTAssertFalse(controller.latchedOff, "leaving during the first build is not a renderer failure")
        XCTAssertNil(view.renderer.uploadedEpoch)
        XCTAssertFalse(controller.probe.hasScene)
        XCTAssertTrue(m.flight3DAvailable)

        // The same late build, arriving after the pilot has come back to a new view.
        let next = try makeView()
        controller.attach(view: next, model: m)
        controller.finishBuild(handMadeScene(), token: token)
        XCTAssertNil(next.renderer.uploadedEpoch, "a scene built for a view that is gone reached the new view")
        XCTAssertFalse(controller.probe.hasScene)

        _ = await eventually(withinS: 0.3, ticking: false) { false }    // anything said would be said after a hop
        XCTAssertFalse(controller.latchedOff)
        XCTAssertNil(m.transientMessage, "nothing is said about a build nobody is waiting for")
        XCTAssertTrue(m.flight3DActive)
    }

    // MARK: - Heat

    func testThermalSeriousSlowsRelayoutsAndShowsChipWithoutFrames() throws {
        let view = try makeView(CGSize(width: 1_200, height: 1_000))
        let m = coolModel()
        controller.attach(view: view, model: m)
        layOut(view)
        controller.update(model: m, feed: held)
        controller.checkWatchdog(nowS: clock.nowS)
        XCTAssertFalse(controller.isSlow)
        XCTAssertFalse(controller.status.chips.contains { $0.text == Flight3DWording.slowed })
        let coolScale = view.contentScaleFactor
        let frames = m.renderMeter.count

        m.thermalSerious = true
        controller.update(model: m, feed: held)      // what the model's publish does through the hosted view
        controller.pauseLinkForTesting()             // a parked aircraft: nothing is due, and no frame will come
        clock.nowS += 1
        controller.checkWatchdog(nowS: clock.nowS)   // the screen's timer, and nothing else
        XCTAssertTrue(controller.isSlow)
        XCTAssertEqual(controller.probe.phase, .slowed)
        XCTAssertTrue(controller.status.chips.contains { $0.text == Flight3DWording.slowed },
                      "the pilot is not told why the picture got cheaper: \(controller.status.chips.map(\.text))")
        XCTAssertEqual(controller.probe.isLinkPaused, false, "the change of pace wakes the link")
        view.layoutIfNeeded()
        XCTAssertLessThan(view.contentScaleFactor, coolScale - 0.05, "the pixel budget was not cut")
        XCTAssertEqual(m.renderMeter.count, frames, "none of this waited for a frame")
    }

    func testThermalExitAfterDwellThenNextEntryStartsNormal() async throws {
        let view = try makeView()
        let m = coolModel()
        m.flight3DActive = true
        controller.attach(view: view, model: m)
        layOut(view)
        controller.update(model: m, feed: held)
        m.thermalSerious = true
        controller.update(model: m, feed: held)

        // Only the screen's timer runs from here on: nothing below waits, so no frame is drawn in between.
        let t0 = clock.nowS
        for second in 0 ..< Int(Flight3DLimits.thermalExitAfterS) {
            clock.nowS = t0 + Double(second)
            controller.checkWatchdog(nowS: clock.nowS)
        }
        XCTAssertEqual(controller.probe.phase, .slowed, "hot for less than the dwell: slowed, and still open")
        XCTAssertTrue(m.flight3DActive)

        clock.nowS = t0 + Flight3DLimits.thermalExitAfterS + 1
        controller.checkWatchdog(nowS: clock.nowS)
        XCTAssertEqual(controller.probe.phase, .exit)
        let left = await eventually(withinS: 5, ticking: false) { !m.flight3DActive }
        XCTAssertTrue(left, "still hot after the dwell, and the 3D view stayed open")
        XCTAssertEqual(m.transientMessage?.text, Flight3DWording.hot)
        XCTAssertEqual(m.transientMessage?.tone, .warn)
        XCTAssertFalse(controller.latchedOff, "heat closes the view for now, not for the rest of the run")

        controller.detach(view: view)                // what leaving the 3D view does
        let next = try makeView()
        controller.attach(view: next, model: m)
        XCTAssertEqual(controller.probe.phase, .normal, "a new entry does not inherit the last one's heat")
        XCTAssertFalse(controller.isSlow)
    }

    // MARK: - Cost and wake-ups

    func testUnchangedSourceKeyBuildsNoInputs() throws {
        let view = try makeView()
        let m = coolModel()
        controller.attach(view: view, model: m)
        XCTAssertEqual(controller.conversionCount, 0)
        controller.update(model: m, feed: held)
        XCTAssertEqual(controller.conversionCount, 1)
        for _ in 0 ..< 200 { controller.update(model: m, feed: held) }
        XCTAssertEqual(controller.conversionCount, 1, "a model that did not change was converted again")

        var turned = held
        turned.courseDeg = 45
        controller.update(model: m, feed: turned)
        XCTAssertEqual(controller.conversionCount, 2, "a change the key carries is converted")
        controller.update(model: m, feed: turned)
        XCTAssertEqual(controller.conversionCount, 2)
    }

    func testCommandsWakeThePausedLink() throws {
        let view = try makeView()
        let m = coolModel()
        controller.attach(view: view, model: m)
        layOut(view)
        controller.update(model: m, feed: held)

        let commands: [(name: String, run: () -> Void)] = [
            ("drag", { self.controller.drag(dxPt: 12, dyPt: -4) }),
            ("end of drag", { self.controller.endDrag() }),
            ("camera toggle", { self.controller.toggleCameraMode() }),
            ("range", { self.controller.cycleRange() }),
            ("viewport", { self.controller.viewportChanged(widthPt: 700, heightPt: 500, scale: 2) }),
            ("insets", { self.controller.setInsets(topPt: 90, bottomPt: 140) }),
        ]
        for command in commands {
            controller.pauseLinkForTesting()
            XCTAssertEqual(controller.probe.isLinkPaused, true)
            command.run()
            XCTAssertEqual(controller.probe.isLinkPaused, false, "\(command.name) left the display link paused")
        }

        // The same size and the same insets again change nothing, and wake nothing.
        controller.pauseLinkForTesting()
        controller.viewportChanged(widthPt: 700, heightPt: 500, scale: 2)
        controller.setInsets(topPt: 90, bottomPt: 140)
        XCTAssertEqual(controller.probe.isLinkPaused, true)
    }

    func testNothingPublishedSynchronouslyByAttachUpdateOrDetach() async throws {
        let view = try makeView()
        let m = coolModel()
        let events = Tally()                         // the controller, its label store and the model
        let statusEvents = Tally()                   // the controller alone
        let sinks = [
            controller.objectWillChange.sink { _ in
                events.count += 1
                statusEvents.count += 1
            },
            controller.labelStore.objectWillChange.sink { _ in events.count += 1 },
            m.objectWillChange.sink { _ in events.count += 1 },
        ]
        XCTAssertEqual(sinks.count, 3)

        // Each of these is called from inside a SwiftUI view update, where a publish is an error at run time.
        controller.attach(view: view, model: m)
        XCTAssertEqual(events.count, 0, "attach published during the view update that made the view")
        controller.setInsets(topPt: 80, bottomPt: 120)
        controller.update(model: m, feed: held)
        XCTAssertEqual(events.count, 0, "update published during a view update")
        layOut(view)
        XCTAssertEqual(events.count, 0, "a layout pass published")
        controller.detach(view: view)
        XCTAssertEqual(events.count, 0, "detach published during a teardown")

        // What the screen shows is published once the run loop has turned.
        controller.attach(view: view, model: m)
        controller.update(model: m, feed: held)
        XCTAssertEqual(events.count, 0)
        XCTAssertEqual(controller.cover, .waitingForPosition, "nothing was published, so the screen still shows the old cover")
        let published = await eventually(withinS: 5, ticking: false) { statusEvents.count > 0 }
        XCTAssertTrue(published, "the status was never published after the attachment")
        XCTAssertNotEqual(controller.cover, .waitingForPosition, "the published status knows of the position")
        sinks.forEach { $0.cancel() }
    }
}
#endif
