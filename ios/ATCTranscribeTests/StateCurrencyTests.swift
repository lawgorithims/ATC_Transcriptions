import XCTest
import MapKit
import MapLibre
@testable import ATCTranscribe

/// M4 (remediation): a returning mic-permission grant may start capture ONLY if nothing moved under
/// the async dialog. The decision is a pure predicate so it is testable without the (untestable)
/// system permission prompt.
final class StartPermissionGuardTests: XCTestCase {

    private func current(sessionMatches: Bool = true, status: SessionStatus = .starting,
                         sceneActive: Bool = true, source: SourceKind = .microphone,
                         requested: SourceKind = .microphone) -> Bool {
        AppModel.captureRequestStillCurrent(sessionMatches: sessionMatches, status: status,
                                            sceneActive: sceneActive, source: source, requested: requested)
    }

    func testAllCurrentProceeds() {
        XCTAssertTrue(current(), "the untouched grant must proceed")
    }

    func testStaleSessionAborts() {
        // A model swap replaced the session while the dialog was open.
        XCTAssertFalse(current(sessionMatches: false))
    }

    func testNonStartingStatusAborts() {
        // Stop pressed during the dialog moved status to .stopped; a running session is .live.
        XCTAssertFalse(current(status: .stopped))
        XCTAssertFalse(current(status: .live))
        XCTAssertFalse(current(status: .idle))
    }

    func testBackgroundedAborts() {
        XCTAssertFalse(current(sceneActive: false))
    }

    func testSourceRePickAborts() {
        // The user switched the input source while the mic dialog was open.
        XCTAssertFalse(current(source: .usbAudio, requested: .microphone))
        XCTAssertFalse(current(source: .microphone, requested: .usbAudio))
        XCTAssertFalse(current(source: .liveFeed, requested: .microphone))
    }

    func testUsbToUsbProceeds() {
        XCTAssertTrue(current(source: .usbAudio, requested: .usbAudio))
    }
}

/// M7 (remediation): the saved-map-camera freshness rule — restore a rebuilt map to the user's last
/// pan/zoom only within 30 min, so a thermal blip restores but an hours-later return re-frames.
final class MapCameraTests: XCTestCase {

    private func fresh(_ ageSeconds: TimeInterval) -> Bool {
        let saved = Date(timeIntervalSince1970: 1_000_000)
        return SavedMapCamera.cameraIsFresh(savedAt: saved, now: saved.addingTimeInterval(ageSeconds))
    }

    func testFreshWithinWindow() {
        XCTAssertTrue(fresh(0),          "just-saved must be fresh")
        XCTAssertTrue(fresh(29 * 60),    "29 min must be fresh")
    }

    func testStaleAtAndBeyondWindow() {
        XCTAssertFalse(fresh(30 * 60),   "exactly 30 min is the cutoff — stale")
        XCTAssertFalse(fresh(31 * 60),   "31 min must be stale")
    }

    func testNegativeAgeIsNotFresh() {
        // Clock skew / a savedAt in the future must never read as fresh.
        XCTAssertFalse(fresh(-10))
    }

    // MARK: restoring onto the globe

    private let phone = CGSize(width: 402, height: 874), iPad = CGSize(width: 1024, height: 1366)
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func rect(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) -> MKMapRect {
        let a = MKMapPoint(CLLocationCoordinate2D(latitude: maxLat, longitude: minLon))
        let b = MKMapPoint(CLLocationCoordinate2D(latitude: minLat, longitude: maxLon))
        return MKMapRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
    /// What an iPhone's four screen corners unproject to on the globe at the launch view.
    private var phoneLaunchRect: MKMapRect { rect(minLat: -9, maxLat: 70.8, minLon: -178.8, maxLon: -13.2) }

    /// The South Pole launch: a region reaching the globe's horizon must not be restored.
    func testAHorizonWideRegionIsNotRestored() {
        XCTAssertNil(SavedMapCamera(rect: phoneLaunchRect, now: now).restorePose(viewSize: phone))
    }

    /// The launch view is a placeholder. Restoring it is what stopped a late fix from framing the aircraft.
    func testTheUntouchedLaunchViewIsNotRestored() {
        let us = CLLocationCoordinate2D(latitude: 39, longitude: -96)
        let cam = SavedMapCamera(center: us, zoom: 3.2, visible: phoneLaunchRect, now: now)
        XCTAssertTrue(cam.isLaunchView)
        XCTAssertNil(cam.restorePose(viewSize: phone))
        // One tap of zoom in is the pilot's own view and does come back.
        XCTAssertEqual(SavedMapCamera(center: us, zoom: 4.2, visible: phoneLaunchRect, now: now)
            .restorePose(viewSize: phone)?.zoom, 4.2)
    }

    /// A route or first fix that arrives mid-drag must not pull the map away, so a gesture counts as
    /// framing when it starts. The app's own camera moves must not count, or a late fix never frames.
    func testOnlyAPilotGestureCountsAsFraming() {
        let gestures: [MLNCameraChangeReason] = [.gesturePan, .gesturePinch, .gestureRotate, .gestureZoomIn,
                                                 .gestureZoomOut, .gestureOneFingerZoom, .gestureTilt]
        for g in gestures {
            XCTAssertTrue(MapLibreChartView.Coordinator.isPilotGesture(g))
            XCTAssertTrue(MapLibreChartView.Coordinator.isPilotGesture([.programmatic, g]))
        }
        for r: MLNCameraChangeReason in [[], .programmatic, .resetNorth, .transitionCancelled] {
            XCTAssertFalse(MapLibreChartView.Coordinator.isPilotGesture(r))
        }
    }

    func testAMapLibreViewComesBackExactly() throws {
        let c = CLLocationCoordinate2D(latitude: 42.36, longitude: -71.0)
        let cam = SavedMapCamera(center: c, zoom: 8.5, visible: rect(minLat: 41, maxLat: 43.6, minLon: -72, maxLon: -70),
                                 now: now)
        for size in [phone, iPad] {
            let p = try XCTUnwrap(cam.restorePose(viewSize: size))
            XCTAssertEqual(p, SavedMapCamera.Pose(center: Coord(lat: 42.36, lon: -71), zoom: 8.5))
        }
    }

    /// A region with no zoom (saved by the classic map) from a normal iPad view still restores.
    func testANormalIPadRegionRestores() throws {
        let cam = SavedMapCamera(rect: rect(minLat: 40, maxLat: 44, minLon: -73, maxLon: -69), now: now)
        let p = try XCTUnwrap(cam.restorePose(viewSize: iPad))
        XCTAssertEqual(p.center.lat, 42, accuracy: 0.1)
        XCTAssertEqual(p.center.lon, -71, accuracy: 0.001)
        let shownLon = 1024 / (512 * pow(2, p.zoom)) * 360
        XCTAssertGreaterThanOrEqual(shownLon, 3.99, "the whole region stays in view")
        XCTAssertLessThan(shownLon, 6, "and it is not zoomed far out")
    }

    func testUnusableNumbersAreNotRestored() {
        let r = rect(minLat: 40, maxLat: 44, minLon: -73, maxLon: -69)
        let bad: [(Double, Double, Double)] = [(-85.05, 27.3, 22), (.nan, -71, 8), (42, .infinity, 8), (42, -71, .nan)]
        for (lat, lon, zoom) in bad {
            let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            XCTAssertNil(SavedMapCamera(center: c, zoom: zoom, visible: r, now: now).restorePose(viewSize: iPad))
        }
    }

    // MARK: framing a route

    func testARouteIsFramedWhole() throws {
        let bos = CLLocationCoordinate2D(latitude: 42.36, longitude: -71.01)
        let dca = CLLocationCoordinate2D(latitude: 38.85, longitude: -77.04)
        XCTAssertNil(SavedMapCamera.routePose([bos], viewSize: phone, onGlobe: true))
        let flat = try XCTUnwrap(SavedMapCamera.routePose([bos, dca], viewSize: phone, onGlobe: false))
        XCTAssertEqual(flat.center.lat, 40.6, accuracy: 0.1)
        XCTAssertEqual(flat.center.lon, -74.025, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual((402 - 120) / (512 * pow(2, flat.zoom)) * 360, 6.02, "both ends are in view")
        // The globe draws the ground smaller by cos(latitude), so it zooms in, but by no more than that.
        let globe = try XCTUnwrap(SavedMapCamera.routePose([bos, dca], viewSize: phone, onGlobe: true))
        XCTAssertEqual(globe.zoom - flat.zoom, -log2(cos(38.85 * .pi / 180)), accuracy: 1e-6)
    }

    /// Guam is past the horizon from the launch view, which is where the old corner solve went to the pole.
    func testARouteBeyondTheHorizonStillFramesOnTheRoute() throws {
        let p = try XCTUnwrap(SavedMapCamera.routePose([.init(latitude: 13.48, longitude: 144.8),
                                                        .init(latitude: 15.12, longitude: 145.73)],
                                                       viewSize: phone, onGlobe: true))
        XCTAssertEqual(p.center.lat, 14.3, accuracy: 0.1)
        XCTAssertEqual(p.center.lon, 145.265, accuracy: 0.001)
        XCTAssertGreaterThan(p.zoom, 5)
    }
}
