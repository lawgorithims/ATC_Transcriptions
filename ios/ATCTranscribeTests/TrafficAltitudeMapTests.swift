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
                                      groundSpeedKt: 110, trackDeg: 0, altEllipsoidFt: 4_900))
        XCTAssertEqual(m.ownAltitudes, OwnAltitudes(ellipsoidFt: 4_900))
        m.gpsClock = { t0.addingTimeInterval(600) }
        XCTAssertEqual(m.ownAltitudes, OwnAltitudes())
    }

    /// A Stratux that drops with online traffic off has no publisher left to clear its last aircraft.
    func testAnAircraftNoFeedClearsStillComesOffTheMap() {
        let m = AppModel(), t0 = Date()
        func plane(_ hex: String, heard: Double) -> Aircraft { Aircraft(hex: hex, callsign: hex, lat: 42, lon: -71, altGeomFt: 5_500, fetchedAt: t0, seenSec: heard, seenPosSec: heard) }
        m.showTraffic([plane("A1", heard: 0), plane("A2", heard: 40)], updatedAt: t0)
        m.ageTraffic(now: t0.addingTimeInterval(15))
        XCTAssertEqual(m.aircraft.map(\.hex), ["A1", "A2"])
        m.ageTraffic(now: t0.addingTimeInterval(25))
        XCTAssertEqual(m.aircraft.map(\.hex), ["A1"])
        XCTAssertEqual(m.aircraftUpdatedAt, t0)
        m.ageTraffic(now: t0.addingTimeInterval(61))
        XCTAssertTrue(m.aircraft.isEmpty)
        XCTAssertNil(m.aircraftUpdatedAt)
    }

    /// With no feed and no fix arriving, nothing else would draw the map again without the number.
    func testANumberThatGrowsTooOldRedrawsTheMap() {
        let m = AppModel(), t0 = Date()
        m.trafficAltitudeTagsEnabled = true
        m.showTraffic([Aircraft(hex: "a1", altGeomFt: 5_500, fetchedAt: t0, seenSec: 0, seenPosSec: 0)], updatedAt: t0)
        var drawn = 0
        let watch = m.objectWillChange.sink { drawn += 1 }
        m.ageTraffic(now: t0.addingTimeInterval(10))
        XCTAssertEqual(drawn, 0)
        m.ageTraffic(now: t0.addingTimeInterval(17))
        XCTAssertEqual(drawn, 1)
        m.ageTraffic(now: t0.addingTimeInterval(40))
        XCTAssertEqual(drawn, 1)
        watch.cancel()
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
