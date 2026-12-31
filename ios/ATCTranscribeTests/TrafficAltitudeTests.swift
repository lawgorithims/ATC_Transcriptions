import XCTest
@testable import ATCTranscribe

/// The relative-altitude number beside live traffic: what it says, and when it says nothing.
final class TrafficAltitudeTests: XCTestCase {

    private func plane(geom: Int? = nil, baro: Int? = nil, onGround: Bool = false, hex: String = "a1") -> Aircraft {
        Aircraft(hex: hex, altBaroFt: baro, altGeomFt: geom, onGround: onGround, fetchedAt: Date(), seenSec: 0, seenPosSec: 0)
    }

    private func tag(_ ac: Aircraft, _ own: OwnAltitudes) -> String? { TrafficAltitude.tags(for: [ac], own: own)[ac.hex] }

    // MARK: the number

    func testTheNumberIsSignedHundredsOfFeet() {
        let own = OwnAltitudes(ellipsoidFt: 8_000)
        XCTAssertEqual(tag(plane(geom: 8_500), own), "+5", "500 ft above")
        XCTAssertEqual(tag(plane(geom: 1_000), own), "-70", "7,000 ft below")
        XCTAssertEqual(tag(plane(geom: 8_000), own), "0")
        XCTAssertEqual(tag(plane(geom: 35_000), own), "+270")
    }

    func testItRoundsToTheNearestHundredOnBothSides() {
        let own = OwnAltitudes(ellipsoidFt: 5_000)
        XCTAssertEqual(tag(plane(geom: 5_049), own), "0")
        XCTAssertEqual(tag(plane(geom: 4_951), own), "0", "never \"-0\"")
        XCTAssertEqual(tag(plane(geom: 5_051), own), "+1")
        XCTAssertEqual(tag(plane(geom: 4_949), own), "-1")
    }

    func testOnlyANegativeNumberIsDrawnBelowTheSymbol() {
        XCTAssertTrue(TrafficAltitude.isBelow("-1"))
        XCTAssertFalse(TrafficAltitude.isBelow("0"))
        XCTAssertFalse(TrafficAltitude.isBelow("+1"))
    }

    func testTheCardSaysTheSameThingInWords() {
        XCTAssertEqual(TrafficAltitude.words(hundreds: 5), "500 ft above")
        XCTAssertEqual(TrafficAltitude.words(hundreds: -70), "7,000 ft below")
        XCTAssertEqual(TrafficAltitude.words(hundreds: 0), "Same altitude")
    }

    // MARK: like with like

    /// Pressure altitude against GPS altitude is a number that looks right and is wrong. There must be none.
    func testAPressureAltitudeIsNeverComparedWithAGPSAltitude() {
        XCTAssertNil(tag(plane(baro: 8_500), OwnAltitudes(ellipsoidFt: 8_000)))
        XCTAssertNil(tag(plane(geom: 8_500), OwnAltitudes(pressureFt: 8_000)))
    }

    func testGPSHeightsAreUsedFirstAndPressureWhenThatIsAllThereIs() {
        let own = OwnAltitudes(ellipsoidFt: 8_000, pressureFt: 7_400)
        XCTAssertEqual(tag(plane(geom: 9_000, baro: 8_600), own), "+10")
        XCTAssertEqual(tag(plane(baro: 8_600), own), "+12")
    }

    func testNoNumberOnTheGroundOrWithoutAnAltitude() {
        let own = OwnAltitudes(ellipsoidFt: 8_000, pressureFt: 8_000)
        XCTAssertNil(tag(plane(geom: 600, onGround: true), own))
        XCTAssertNil(tag(plane(), own))
        XCTAssertTrue(TrafficAltitude.tags(for: [plane(geom: 9_000, baro: 9_000)], own: OwnAltitudes()).isEmpty)
    }

    // MARK: your own altitude

    private func fix(msl: Double?, ellipsoid: Double?, accuracy: Double?) -> DeviceFix {
        DeviceFix(coord: Coord(lat: 32.9, lon: -97.0), altitudeMSLm: msl, horizontalAccuracyM: 5,
                  verticalAccuracyM: accuracy, altitudeEllipsoidalM: ellipsoid)
    }

    func testTheDeviceGivesItsHeightAboveTheEllipsoid() throws {
        let own = OwnAltitudes(device: fix(msl: 1_030, ellipsoid: 1_000, accuracy: 5))
        XCTAssertEqual(try XCTUnwrap(own.ellipsoidFt), 3_280.8, accuracy: 0.1)
        XCTAssertNil(own.pressureFt)
    }

    func testAPoorOrUnstatedDeviceAltitudeIsNotUsed() {
        for accuracy in [nil, -1, 0, 51, .nan] as [Double?] {
            XCTAssertEqual(OwnAltitudes(device: fix(msl: 1_030, ellipsoid: 1_000, accuracy: accuracy)), OwnAltitudes())
        }
        XCTAssertEqual(OwnAltitudes(device: fix(msl: 1_030, ellipsoid: nil, accuracy: 5)), OwnAltitudes())
    }

    func testAnEllipsoidHeightFarFromSeaLevelIsNotBelieved() {
        XCTAssertEqual(OwnAltitudes.checkedEllipsoidFt(5_100, mslFt: 5_200), 5_100)
        XCTAssertNil(OwnAltitudes.checkedEllipsoidFt(0, mslFt: 5_200))
        XCTAssertNil(OwnAltitudes.checkedEllipsoidFt(5_100, mslFt: nil))
        XCTAssertNil(OwnAltitudes.checkedEllipsoidFt(.infinity, mslFt: 5_200))
    }

    // MARK: Stratux traffic

    private func stratux(_ fields: String) throws -> Aircraft {
        let json = "{\"Icao_addr\": 10547612, \(fields)}"
        return try XCTUnwrap(JSONDecoder().decode(StratuxTraffic.self, from: Data(json.utf8)).aircraft(receivedAt: Date()))
    }

    func testAStratuxTargetsGPSHeightIsItsPressureAltitudePlusTheDifferenceItSends() throws {
        let ac = try stratux("\"Alt\": 7000, \"AltIsGNSS\": false, \"GnssDiffFromBaroAlt\": -250, \"AgeLastAlt\": 0.4")
        XCTAssertEqual(ac.altBaroFt, 7_000)
        XCTAssertEqual(ac.altGeomFt, 6_750)
    }

    func testAStratuxTargetSendingGPSHeightIsNotReadAsPressureAltitude() throws {
        let plain = try stratux("\"Alt\": 7000, \"AltIsGNSS\": true, \"GnssDiffFromBaroAlt\": 0, \"AgeLastAlt\": 0.4")
        XCTAssertNil(plain.altBaroFt)
        XCTAssertEqual(plain.altGeomFt, 7_000)
        let both = try stratux("\"Alt\": 7000, \"AltIsGNSS\": true, \"GnssDiffFromBaroAlt\": 200, \"AgeLastAlt\": 0.4")
        XCTAssertEqual(both.altBaroFt, 6_800)
    }

    func testAMissingOrImpossibleDifferenceGivesNoGPSHeight() throws {
        for diff in ["0", "5000", "-5000"] {
            let ac = try stratux("\"Alt\": 7000, \"GnssDiffFromBaroAlt\": \(diff)")
            XCTAssertEqual(ac.altBaroFt, 7_000)
            XCTAssertNil(ac.altGeomFt, diff)
        }
    }

    /// Stratux gives a target it has no altitude for `Alt` 0 and a very old `AgeLastAlt`. That is not sea level.
    func testAStratuxTargetThatNeverSentAnAltitudeHasNone() throws {
        let ac = try stratux("\"Alt\": 0, \"GnssDiffFromBaroAlt\": 100, \"AgeLastAlt\": 2475.6")
        XCTAssertNil(ac.altBaroFt)
        XCTAssertNil(ac.altGeomFt)
    }

    // MARK: Stratux ownship

    private func gps(msl: Double = 5_000, hae: Double = 4_900, pressure: Double = 5_300, source: Int = 1,
                     baroAt: String = "0001-01-01T00:41:30.5Z", fixAt: String = "0001-01-01T00:41:31.2Z") throws -> StratuxGPS {
        let json = """
        {"GPSLatitude": 32.9, "GPSLongitude": -97.0, "GPSFixQuality": 1, "GPSSatellites": 9, "GPSAltitudeMSL": \(msl),
         "GPSHeightAboveEllipsoid": \(hae), "BaroPressureAltitude": \(pressure), "BaroSourceType": \(source),
         "BaroLastMeasurementTime": "\(baroAt)", "GPSLastFixLocalTime": "\(fixAt)"}
        """
        return try JSONDecoder().decode(StratuxSituation.self, from: Data(json.utf8)).gps
    }

    func testAStratuxGivesBothOfYourAltitudes() throws {
        let g = try gps()
        XCTAssertEqual(g.altEllipsoidFt, 4_900)
        XCTAssertEqual(g.altPressureFt, 5_300)
    }

    func testAStratuxWithNoEllipsoidHeightOrNoSensorSaysSo() throws {
        XCTAssertNil(try gps(msl: 200, hae: 0).altEllipsoidFt, "0 is \"none\", even near sea level")
        XCTAssertNil(try gps(source: 0).altPressureFt)
    }

    func testAStoppedSensorOrAPressurizedCabinIsNotYourAltitude() throws {
        XCTAssertNil(try gps(baroAt: "0001-01-01T00:40:00Z").altPressureFt)
        XCTAssertNil(try gps(msl: 24_000, hae: 23_900, pressure: 8_000).altPressureFt)
        XCTAssertNil(try gps(baroAt: "garbage").altPressureFt)
    }

    func testTheReceiverClockIsReadAcrossMidnightAndNeverTraps() throws {
        let before = try XCTUnwrap(StratuxSituation.receiverSeconds("0001-01-01T23:59:59.5Z"))
        let after = try XCTUnwrap(StratuxSituation.receiverSeconds("0001-01-02T00:00:01Z"))
        XCTAssertEqual(after - before, 1.5, accuracy: 0.001)
        for odd in [nil, "", "Z", "T", "TZ", "0001-01-01Z", "0001-01-01T00:41Z", "a-b-cTd:e:fZ", "0001-01-01T00:00:00+01:00"] {
            XCTAssertNil(StratuxSituation.receiverSeconds(odd), odd ?? "nil")
        }
    }
}
