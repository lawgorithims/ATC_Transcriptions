import XCTest
import CoreLocation
@testable import ATCTranscribe

/// A number no aircraft, storm or receiver can have costs that one value, never the app and never the target.
final class DamagedFeedNumberTests: XCTestCase {

    private let at = Date(timeIntervalSince1970: 1_793_753_700)

    private func internet(_ fields: String) throws -> Aircraft {
        let json = #"{"ac":[{"hex":"abc","seen":1,\#(fields)}]}"#
        return try XCTUnwrap(Aircraft.decode(Data(json.utf8), fetchedAt: at).aircraft.first)
    }

    private func stratux(_ fields: String) throws -> Aircraft {
        let json = #"{"Icao_addr":11259375,"Age":1,\#(fields)}"#
        return try XCTUnwrap(JSONDecoder().decode(StratuxTraffic.self, from: Data(json.utf8)).aircraft(receivedAt: at))
    }

    // MARK: 8 — altitude

    func testAnImpossibleAltitudeIsUnknownAndNotOnTheGround() throws {
        for (raw, feet) in [("1e300", nil), ("-1e300", nil), ("1e19", nil), ("100001", nil), ("35000.5", 35_000),
                            ("35000", 35_000), ("-300", -300)] as [(String, Int?)] {
            let net = try internet(#""alt_baro":\#(raw)"#), box = try stratux(#""Alt":\#(raw)"#)
            XCTAssertEqual(net.altBaroFt, feet, raw)
            XCTAssertEqual(box.altBaroFt, feet, raw)
            XCTAssertFalse(net.onGround || box.onGround, raw)
        }
    }

    func testOnlyGroundIsGround() throws {
        XCTAssertTrue(try internet(#""alt_baro":"ground""#).onGround)
        let odd = try internet(#""alt_baro":"garbage""#)
        XCTAssertFalse(odd.onGround, "unreadable is unknown, not parked")
        XCTAssertNil(odd.altBaroFt)
    }

    // MARK: 9 — speed, track, position, age

    func testAnImpossibleSpeedTrackOrPlaceIsDroppedAndTheAircraftKept() throws {
        let net = try internet(#""gs":1e19,"track":1e19,"dst":-1e19,"lat":1000,"lon":-71"#)
        let box = try stratux(#""Speed":1e19,"Speed_valid":true,"Track":1e19,"Distance":1e300,"Lat":42,"Lng":1e300,"Position_valid":true"#)
        for ac in [net, box] {
            XCTAssertNil(ac.gsKt); XCTAssertNil(ac.trackDeg); XCTAssertNil(ac.distanceNm)
            XCTAssertNil(ac.coordinate); XCTAssertNil(ac.lat); XCTAssertNil(ac.lon)
        }
        let good = try internet(#""gs":140.7,"track":283.1,"dst":18.3,"lat":42.5,"lon":-71.2"#)
        XCTAssertEqual(good.gsKt, 140.7); XCTAssertEqual(good.trackDeg, 283.1); XCTAssertEqual(good.distanceNm, 18.3)
        XCTAssertEqual(good.coordinate, Coord(lat: 42.5, lon: -71.2))
    }

    func testAnAgeInTheFutureStillGoesStale() throws {
        let ac = try internet(#""seen_pos":-1e9"#)
        XCTAssertTrue(ac.isStale(window: 30, now: at.addingTimeInterval(31)))
    }

    func testAnImpossibleStratuxPositionIsNoPosition() throws {
        for (lat, lon) in [("1e300", "-71"), ("42", "1e300"), ("91", "0.5")] {
            let json = #"{"GPSLatitude":\#(lat),"GPSLongitude":\#(lon),"GPSFixQuality":2}"#
            let gps = try JSONDecoder().decode(StratuxSituation.self, from: Data(json.utf8)).gps
            XCTAssertNil(gps.coordinate); XCTAssertFalse(gps.hasFix)
        }
    }

    // MARK: the device's own GPS, which an external receiver can feed

    func testADamagedDeviceFixDoesNotReachTheReadout() throws {
        let d = DeviceLocation()
        func deliver(lat: Double = 42, altitude: Double = 500, speed: Double = 50, accuracy: Double = 5) {
            d.locationManager(CLLocationManager(), didUpdateLocations: [
                CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: -71), altitude: altitude,
                           horizontalAccuracy: accuracy, verticalAccuracy: 5, course: 90, speed: speed, timestamp: Date())])
        }
        deliver(accuracy: 1e300)
        XCTAssertNil(d.fix)
        deliver(lat: 1e300)
        XCTAssertNil(d.fix)
        deliver(altitude: 1e300, speed: 1e300)
        let fix = try XCTUnwrap(d.fix)
        XCTAssertNil(fix.altitudeMSLm); XCTAssertNil(fix.groundSpeedMps)
    }

    // MARK: 10 — radar

    private func window(_ value: Float, n: Int = 40, minLat: Double = 34, minLon: Double = -98, d: Double = 0.05,
                        everywhere: Bool = false) -> Grib2Decoder.Window {
        var v = [Float](repeating: everywhere ? value : -1, count: n * n)
        if !everywhere { for j in 15..<25 { for i in 15..<25 { v[j * n + i] = value } } }
        return Grib2Decoder.Window(referenceTime: nil, discipline: 209, paramCategory: 3, paramNumber: 45, levelType: 102,
                                   levelValue: 500, ni: n, nj: n, minLat: minLat, minLon: minLon, dLat: d, dLon: d, values: v)
    }

    func testADamagedRainFrameIsNoCoverageRatherThanACrash() {
        let target = Coord(lat: 35, lon: -97)
        let r = RainNowcast.forecast(window: window(1e30, everywhere: true), frameAt: at, motion: nil, at: target, now: at)
        guard case .unavailable = r.status else { return XCTFail("\(r.status)") }
        XCTAssertNil(RainNowcast.nearestRainNm(window(1e30, everywhere: true), from: target))
        let one = RainNowcast.forecast(window: window(45, everywhere: true), frameAt: at, motion: nil, at: target, now: at)
        XCTAssertEqual(one.status, .rainingNow(endsInMin: nil), "real rain still reads")
    }

    func testAnImpossibleEchoTopIsUnknownAndStillWarns() throws {
        for bad in [Float(1e19), 3e38, 40] {                     // km: 40 is 131,000 ft
            let cells = RadarCellFinder.cells(from: window(bad), observedAt: at)
            let c = try XCTUnwrap(cells.first)
            XCTAssertNil(c.topsFtMSL)
            XCTAssertEqual(ConvectiveCellDraw.topsText(c), "--")
            let own = ConvectiveOwnship(position: c.centroid, altitudeFtMSL: 60_000, trackDeg: nil, groundSpeedKt: nil)
            XCTAssertEqual(ConvectiveAlert.threats(cells: [c], ownship: own, now: at).count, 1)
        }
    }

    func testAStormWithAWildHeightOrTimeDrawsAndKeys() {
        let ring = [Coord(lat: 40, lon: -90), Coord(lat: 41, lon: -90), Coord(lat: 41, lon: -89)]
        let c = ConvectiveCell(id: "X", label: "X", polygon: ring, topsFtMSL: 1e19, baseFtMSL: -1e19,
                               observedAt: Date(timeIntervalSince1970: Double(Int.max)), validUntil: .distantFuture,
                               severity: nil, movingFromDeg: nil, motionKt: nil)
        XCTAssertEqual(ConvectiveCellDraw.altBlock(c), "--\nSFC")
        XCTAssertTrue(c.dismissKey.hasPrefix("X@"))
    }

    // MARK: others found on the way

    func testAWildAgeIsWords() {
        let far = Date(timeIntervalSinceReferenceDate: 1e300)
        XCTAssertEqual(HazardFeedState.ageText(far, now: at), "0 min")
    }

    func testAWildGridElevationDoesNotCrashTheClimateFold() {
        var acc = ClimateAccumulator()
        let key = "2025060112"
        ClimateMath.fold(year: 2025, ws: [key: 5], wd: [key: 90], t2m: [key: 20], ps: [key: 100],
                         gridElevM: 4_000, fieldElevFt: 13_000, into: &acc)
        XCTAssertEqual(acc.sampleCount, 1)
        XCTAssertNil(FeedNumber.within(1e300, -99_999...99_999))
    }

    func testStoredNumbers() {
        XCTAssertNil(FeedNumber.stored(1e19)); XCTAssertNil(FeedNumber.stored(.nan)); XCTAssertEqual(FeedNumber.stored(29_032), 29_032)
    }
}
