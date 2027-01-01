import XCTest
@testable import ATCTranscribe

extension StratuxTraffic {
    /// One message, from a target already heard on this connection.
    func aircraft(receivedAt: Date) -> Aircraft? {
        let earlier = StratuxAltitude(feet: nil, isEllipsoid: false, stamp: nil, at: .distantPast)
        return aircraft(receivedAt: receivedAt, altitude: altitude(receivedAt: receivedAt, after: earlier))
    }
}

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
    }

    func testNoNumberOnTheGroundOrWithoutAnAltitude() {
        let own = OwnAltitudes(ellipsoidFt: 8_000)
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

    /// Messages of one target in order, as `StratuxService` reads them. Each is what the receiver sends: its whole record.
    private func stratuxSeries(_ messages: [String], heardBefore: Bool = true) throws -> [Aircraft] {
        var known: StratuxAltitude? = heardBefore ? StratuxAltitude(feet: nil, isEllipsoid: false, stamp: "earlier", at: .distantPast) : nil
        let start = Date()
        return try messages.enumerated().map { i, fields in
            let t = try JSONDecoder().decode(StratuxTraffic.self, from: Data("{\"Icao_addr\": 10547612, \(fields)}".utf8))
            let now = start.addingTimeInterval(Double(i))
            let reading = t.altitude(receivedAt: now, after: known)
            known = reading
            return try XCTUnwrap(t.aircraft(receivedAt: now, altitude: reading))
        }
    }
    private func msg(_ alt: Int, gnss: Bool = false, diff: Int = 0, diffAlt: Int? = nil, at stamp: String, age: Double = 0.3, guess: Bool = false, source: Int = 1) -> String {
        """
        "Alt": \(alt), "AltIsGNSS": \(gnss), "GnssDiffFromBaroAlt": \(diff), "AgeLastAlt": \(age), "Last_source": \(source), "Last_GnssDiffAlt": \(diffAlt ?? alt),
        "ExtrapolatedPosition": \(guess), "Last_alt": "0001-01-01T00:10:\(stamp)Z"
        """
    }

    /// A UAT target with no altitude is sent as `Alt` 0 with a fresh time, on every message.
    func testAltitudeZeroFromAStratuxIsNotSeaLevel() throws {
        for diff in [0, -250] {
            let ac = try XCTUnwrap(try stratuxSeries([msg(0, diff: diff, at: "01")]).last)
            XCTAssertNil(ac.altBaroFt)
            XCTAssertNil(ac.altGeomFt)
            XCTAssertNil(tag(ac, OwnAltitudes(ellipsoidFt: 5_400)), "not -55")
        }
    }

    /// The receiver moves `Alt` by the last climb rate between messages. That turns an unknown 0 into 25.
    func testAGuessedAltitudeIsNeverTaken() throws {
        let unknown = try stratuxSeries([msg(0, at: "01"), msg(25, at: "01", guess: true), msg(50, at: "01")])
        XCTAssertEqual(unknown.map(\.altBaroFt), [nil, nil, nil])
        XCTAssertNil(try stratuxSeries([msg(25, at: "01", guess: true)], heardBefore: false)[0].altBaroFt, "first heard while guessed")
        let known = try stratuxSeries([msg(6_000, at: "01"), msg(6_200, at: "01", age: 1.3, guess: true), msg(6_100, at: "03")])
        XCTAssertEqual(known.map(\.altBaroFt), [6_000, 6_000, 6_100])
    }

    /// `AltIsGNSS` goes false on the next message without an altitude, while `Alt` is still the GPS height.
    func testAGPSHeightDoesNotTurnIntoAPressureAltitude() throws {
        let s = try stratuxSeries([msg(5_500, gnss: true, diff: 600, at: "01"), msg(5_500, diff: 600, at: "01"), msg(4_900, diff: 600, at: "02")])
        XCTAssertEqual(s.map(\.altGeomFt), [5_500, 5_500, 5_500])
        XCTAssertEqual(s.map(\.altBaroFt), [4_900, 4_900, 4_900])
        XCTAssertEqual(s.map { tag($0, OwnAltitudes(ellipsoidFt: 6_000)) }, ["-5", "-5", "-5"])
    }

    /// The age is worked out once a second, so the first message with a new altitude still carries the old age.
    func testANewAltitudeIsNotHeldToTheAgeOfTheOldOne() throws {
        let s = try stratuxSeries([msg(6_000, at: "01", age: 20), msg(6_000, at: "01", age: 0.9)])
        XCTAssertEqual(s[1].altitudeTime.timeIntervalSince(s[0].altitudeTime), 20.1, accuracy: 0.01)
    }

    /// The app can join in the middle: `Alt` is a GPS height the last message no longer marks as one.
    func testTheFirstMessageOnAConnectionSettlesNothing() throws {
        let s = try stratuxSeries([msg(5_500, diff: 600, at: "01"), msg(5_500, diff: 600, at: "01"), msg(5_520, gnss: true, diff: 600, at: "02")], heardBefore: false)
        XCTAssertEqual(s.map { tag($0, OwnAltitudes(ellipsoidFt: 6_000)) }, [nil, nil, "-5"], "never +1")
        XCTAssertEqual(try stratuxSeries([msg(5_500, gnss: true, at: "01")], heardBefore: false)[0].altGeomFt, 5_500)
        XCTAssertNil(try stratuxSeries([msg(5_500, gnss: true, at: "01", guess: true)], heardBefore: false)[0].altGeomFt)
    }

    /// Those altitudes are above sea level, or built on the receiver's cabin sensor.
    func testAFLARMOrOGNAltitudeIsNotUsed() throws {
        for gnss in [true, false] {
            let ac = try stratuxSeries([msg(5_000, gnss: gnss, diff: -200, at: "01", source: 4), msg(5_000, diff: -200, at: "01", source: 1)])
            XCTAssertEqual(ac.map(\.altGeomFt), [nil, nil], "nor once another message says it came by ADS-B")
            XCTAssertEqual(ac.map(\.altBaroFt), [nil, nil])
        }
        XCTAssertEqual(try stratuxSeries([msg(5_000, gnss: true, at: "01", source: 2)])[0].altGeomFt, 5_000)
    }

    /// A UAT aircraft that leaves its pressure altitude out for a moment gets its whole GPS height as the difference.
    func testADifferenceMeasuredAtAnotherAltitudeIsNotUsed() throws {
        XCTAssertNil(try stratuxSeries([msg(1_800, diff: 2_000, diffAlt: 0, at: "01")])[0].altGeomFt, "not 3,800")
        XCTAssertNil(try stratuxSeries([msg(5_000, diff: 1_500, diffAlt: 35_000, at: "01")])[0].altGeomFt)
        XCTAssertEqual(try stratuxSeries([msg(5_000, diff: 250, diffAlt: 6_500, at: "01")])[0].altGeomFt, 5_250)
        XCTAssertEqual(try stratuxSeries([msg(5_000, diff: 0, at: "01")])[0].altGeomFt, 5_000, "0 is a difference like any other")
        XCTAssertNil(try stratuxSeries([msg(5_000, diff: 0, diffAlt: 0, at: "01")])[0].altGeomFt, "never sent")
        XCTAssertNil(try stratux("\"Alt\": 5000, \"GnssDiffFromBaroAlt\": 250").altGeomFt, "no telling where it was measured")
    }

    func testAnOldAltitudeIsNotComparedWithYoursOfNow() {
        let t = Date(), own = OwnAltitudes(ellipsoidFt: 6_000)
        var ac = Aircraft(hex: "a1", altGeomFt: 6_500, fetchedAt: t, seenSec: 5, seenPosSec: 5)
        XCTAssertEqual(TrafficAltitude.tags(for: [ac], own: own, now: t.addingTimeInterval(9)), ["a1": "+5"])
        XCTAssertEqual(TrafficAltitude.tags(for: [ac], own: own, now: t.addingTimeInterval(11)), [:])
        ac.altitudeAt = t.addingTimeInterval(-20)       // heard now, but its altitude is older
        XCTAssertEqual(TrafficAltitude.tags(for: [ac], own: own, now: t), [:])
    }

    func testAStratuxTargetsGPSHeightIsItsPressureAltitudePlusTheDifferenceItSends() throws {
        let ac = try stratux("\"Alt\": 7000, \"AltIsGNSS\": false, \"GnssDiffFromBaroAlt\": -250, \"Last_GnssDiffAlt\": 7000, \"AgeLastAlt\": 0.4")
        XCTAssertEqual(ac.altBaroFt, 7_000)
        XCTAssertEqual(ac.altGeomFt, 6_750)
    }

    func testAStratuxTargetSendingGPSHeightIsNotReadAsPressureAltitude() throws {
        let plain = try stratux("\"Alt\": 7000, \"AltIsGNSS\": true, \"GnssDiffFromBaroAlt\": 0, \"AgeLastAlt\": 0.4, \"Last_source\": 1")
        XCTAssertNil(plain.altBaroFt)
        XCTAssertEqual(plain.altGeomFt, 7_000)
        let both = try stratux("\"Alt\": 7000, \"AltIsGNSS\": true, \"GnssDiffFromBaroAlt\": 200, \"Last_GnssDiffAlt\": 7000, \"AgeLastAlt\": 0.4, \"Last_source\": 1")
        XCTAssertEqual(both.altBaroFt, 6_800)
    }

    func testAMissingOrImpossibleDifferenceGivesNoGPSHeight() throws {
        for diff in ["5000", "-5000", "null"] {
            let ac = try stratux("\"Alt\": 7000, \"GnssDiffFromBaroAlt\": \(diff), \"Last_GnssDiffAlt\": 7000")
            XCTAssertEqual(ac.altBaroFt, 7_000)
            XCTAssertNil(ac.altGeomFt, diff)
        }
    }

    func testAnAltitudeFromLongAgoIsDropped() throws {
        let ac = try stratux("\"Alt\": 5000, \"GnssDiffFromBaroAlt\": 100, \"AgeLastAlt\": 2475.6")
        XCTAssertNil(ac.altBaroFt)
        XCTAssertNil(ac.altGeomFt)
    }

    // MARK: Stratux ownship

    private func gps(msl: Double = 5_000, hae: Double = 4_900, accuracy: Double? = 8) throws -> StratuxGPS {
        let json = """
        {"GPSLatitude": 32.9, "GPSLongitude": -97.0, "GPSFixQuality": 1, "GPSSatellites": 9, "GPSAltitudeMSL": \(msl),
         "GPSHeightAboveEllipsoid": \(hae), "GPSVerticalAccuracy": \(accuracy.map { "\($0)" } ?? "null"),
         "BaroPressureAltitude": 5300, "BaroSourceType": 1}
        """
        return try JSONDecoder().decode(StratuxSituation.self, from: Data(json.utf8)).gps
    }

    func testAStratuxGivesYourHeightAboveTheEllipsoid() throws {
        XCTAssertEqual(try gps().altEllipsoidFt, 4_900)
        XCTAssertNil(try gps(msl: 200, hae: 0).altEllipsoidFt, "0 is \"none\", even near sea level")
    }

    func testAPoorStratuxAltitudeIsNotUsed() throws {
        for accuracy in [nil, 0, -1, 51, 999_999] as [Double?] {
            let g = try gps(accuracy: accuracy)
            XCTAssertNil(g.altEllipsoidFt)
            XCTAssertEqual(g.altMSLft, 5_000, "the GPS bar is not this check's business")
        }
    }
}
