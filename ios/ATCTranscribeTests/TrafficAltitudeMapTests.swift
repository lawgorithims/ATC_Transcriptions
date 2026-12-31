import XCTest
import MapKit
@testable import ATCTranscribe

/// The relative-altitude number on its way to the screen: the setting, your altitude, and the classic map's marker.
@MainActor final class TrafficAltitudeMapTests: XCTestCase {

    private let key = "atc.trafficAltitudeTags"
    private var saved: Any?
    override func setUp() async throws { saved = UserDefaults.standard.object(forKey: key) }
    override func tearDown() async throws { UserDefaults.standard.set(saved, forKey: key) }

    func testTheSettingIsOffUntilAskedForAndIsRemembered() {
        UserDefaults.standard.removeObject(forKey: key)
        let m = AppModel()
        XCTAssertFalse(m.trafficAltitudeTagsEnabled)
        XCTAssertTrue(m.trafficAltitudeTags.isEmpty)
        m.trafficAltitudeTagsEnabled = true
        XCTAssertTrue(AppModel().trafficAltitudeTagsEnabled)
    }

    /// A Stratux that has gone quiet leaves a last known altitude. That is no measure of where traffic is now.
    func testAnOldStratuxAltitudeIsNotYours() {
        let m = AppModel(), t0 = Date()
        m.gpsClock = { t0 }
        m.ingestStratuxGPS(StratuxGPS(coordinate: Coord(lat: 42, lon: -71), fixQuality: 2, satellites: 9, altMSLft: 5_000,
                                      groundSpeedKt: 110, trackDeg: 0, altEllipsoidFt: 4_900, altPressureFt: 5_200))
        XCTAssertEqual(m.ownAltitudes, OwnAltitudes(ellipsoidFt: 4_900, pressureFt: 5_200))
        m.gpsClock = { t0.addingTimeInterval(600) }
        XCTAssertEqual(m.ownAltitudes, OwnAltitudes())
    }

    func testTheClassicMapKeepsTheNumberAndTheAircraftUpToDate() throws {
        let mv = MKMapView(), c = ChartMapView.Coordinator()
        func plane(_ geom: Int) -> Aircraft {
            Aircraft(hex: "a1", lat: 42, lon: -71, altGeomFt: geom, trackDeg: 90, fetchedAt: Date(), seenSec: 0, seenPosSec: 0)
        }
        func drawn() throws -> TrafficAnnotation { try XCTUnwrap(mv.annotations.compactMap { $0 as? TrafficAnnotation }.first) }
        c.syncDynamic(mv, aircraft: [plane(5_500)], tags: ["a1": "+5"], ownship: nil)
        XCTAssertEqual(try drawn().tag, "+5")
        c.syncDynamic(mv, aircraft: [plane(4_000)], tags: ["a1": "-10"], ownship: nil)
        XCTAssertEqual(try drawn().tag, "-10")
        XCTAssertEqual(try drawn().aircraft?.altGeomFt, 4_000, "the card opens with the newest values")
        c.syncDynamic(mv, aircraft: [plane(4_000)], ownship: nil)
        XCTAssertEqual(try drawn().tag, "", "switched off")
    }

    func testTheNumberStaysUprightOnTheSideTheTrafficIsOn() throws {
        let v = TrafficMarkerView(annotation: nil, reuseIdentifier: nil)
        let number = try XCTUnwrap(v.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertTrue(number.isHidden)
        v.turn(ChartMapView.Coordinator.symbolTransform(track: 200, heading: 0))
        v.show(tag: "+5")
        XCTAssertFalse(number.isHidden)
        XCTAssertEqual(v.transform, .identity)
        XCTAssertEqual(number.transform, .identity)
        XCTAssertLessThan(number.frame.maxY, 0, "above the symbol")
        v.show(tag: "-70")
        XCTAssertGreaterThan(number.frame.minY, v.bounds.height, "below the symbol")
        v.show(tag: "")
        XCTAssertTrue(number.isHidden)
    }
}
