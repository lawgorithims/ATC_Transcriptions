import XCTest
@testable import ATCTranscribe

/// The hangar keeps every record, refuses a second aircraft with the same callsign, and no speed or
/// elevation that is missing is used as zero.
@MainActor
final class Fix121AircraftTests: XCTestCase {

    override func setUp() { super.setUp(); AircraftStore.clear() }
    override func tearDown() { AircraftStore.clear(); FlightPlan.clear(); super.tearDown() }

    private let good = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","callsign":"N1","type":"C172","glideRatio":9.1}"#
    private let newer = #"{"id":"7F9619FF-8B86-D011-B42D-00C04FC964FF","callsign":"N2","type":"Icon","waterOps":"hover","glideRatio":7.3}"#
    private func store(_ s: String) { UserDefaults.standard.set(Data(s.utf8), forKey: AircraftStore.storageKey) }
    private var aside: [Data] { UserDefaults.standard.array(forKey: AircraftStore.unreadableKey) as? [Data] ?? [] }

    // MARK: unreadable records

    func testOneBadRecordDoesNotEmptyTheHangar() {
        store("[\(good),\(newer)]")
        XCTAssertEqual(AircraftStore.load().map(\.callsign), ["N1"])
        XCTAssertEqual(AircraftStore.unreadableCount, 1, "and the other is set aside, and the hangar says so")
    }

    func testTheNextSaveCannotLoseTheBadRecord() throws {
        store("[\(good),\(newer)]")
        let m = AppModel()
        m.aircraftProfiles.append(AircraftProfile(callsign: "N3", type: "PA28"))
        m.aircraftProfiles.removeAll()
        XCTAssertEqual(aside.count, 1)
        let kept = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(aside.first)) as? [String: Any])
        XCTAssertEqual(kept["callsign"] as? String, "N2")
        XCTAssertEqual(kept["waterOps"] as? String, "hover", "as it was stored")
        XCTAssertEqual(kept["glideRatio"] as? Double, 7.3)
    }

    func testLoadingAgainKeepsOneCopy() {
        store("[\(newer),\(good)]")
        for _ in 0..<3 { _ = AircraftStore.load() }
        XCTAssertEqual(aside.count, 1)
    }

    func testASecondBadRecordIsKeptToo() {
        store("[\(newer)]")
        _ = AircraftStore.load()
        store("[\(newer.replacingOccurrences(of: "N2", with: "N9"))]")
        _ = AircraftStore.load()
        XCTAssertEqual(aside.count, 2)
    }

    func testDataThatIsNotAListIsKeptWhole() {
        store("not json")
        XCTAssertTrue(AircraftStore.load().isEmpty)
        AircraftStore.save([AircraftProfile(callsign: "N3", type: "PA28")])
        XCTAssertEqual(aside, [Data("not json".utf8)])
        XCTAssertEqual(AircraftStore.load().map(\.callsign), ["N3"])
    }

    /// After an update that can read it, a record set aside comes back by itself.
    func testARecordThatCanBeReadAgainComesBack() {
        store("[\(good)]")
        UserDefaults.standard.set([Data(newer.replacingOccurrences(of: "hover", with: "amphibian").utf8)],
                                  forKey: AircraftStore.unreadableKey)
        XCTAssertEqual(AircraftStore.load().map(\.callsign), ["N1", "N2"])
        XCTAssertEqual(AircraftStore.unreadableCount, 0)
        XCTAssertEqual(AircraftStore.load().map(\.callsign), ["N1", "N2"], "and it was saved")
    }

    // MARK: one callsign, one aircraft

    func testASecondAircraftWithTheSameCallsignIsRefused() {
        let m = AppModel()
        m.saveAircraft(AircraftProfile(callsign: "N8925T", type: "Seneca", glideRatio: 9))
        m.saveAircraft(AircraftProfile(callsign: " n8925t ", type: "Seneca", glideRatio: 6))
        m.updateAircraft(AircraftProfile(callsign: "N8925T", type: "Seneca", glideRatio: 6))
        XCTAssertEqual(m.aircraftProfiles.count, 1)
        XCTAssertEqual(m.selectedAircraft?.glideRatio, 9)
    }

    func testRenamingOntoAnotherIsRefusedAndAnEditIsNot() throws {
        let m = AppModel()
        m.saveAircraft(AircraftProfile(callsign: "N1", type: "A"))
        m.saveAircraft(AircraftProfile(callsign: "N2", type: "B"))
        var two = try XCTUnwrap(m.aircraftProfiles.last)
        two.callsign = "n1"
        m.updateAircraft(two)
        XCTAssertEqual(m.aircraftProfiles.map(\.callsign), ["N1", "N2"])
        two.callsign = "N2"; two.glideRatio = 8
        m.updateAircraft(two)
        XCTAssertEqual(m.aircraftProfiles.last?.glideRatio, 8)
    }

    /// Duplicates saved by an earlier version are neither merged nor locked.
    func testExistingDuplicatesStayAndCanBeCorrected() throws {
        let m = AppModel()
        m.aircraftProfiles = [AircraftProfile(callsign: "N1", type: "A"), AircraftProfile(callsign: "N1", type: "B")]
        for a in m.aircraftProfiles { XCTAssertTrue(m.callsignInUse(a.callsign, except: a.id)) }
        var second = try XCTUnwrap(m.aircraftProfiles.last)
        second.glideRatio = 7
        m.updateAircraft(second)
        XCTAssertEqual(m.aircraftProfiles.count, 2)
        XCTAssertEqual(m.aircraftProfiles.last?.glideRatio, 7)
        second.callsign = "N2"
        m.updateAircraft(second)
        XCTAssertFalse(m.callsignInUse("N1", except: try XCTUnwrap(m.aircraftProfiles.first).id))
    }

    func testTwoAircraftWithNoCallsignAreNotDuplicates() {
        let m = AppModel()
        m.saveAircraft(AircraftProfile(callsign: "", type: "A"))
        m.saveAircraft(AircraftProfile(callsign: " ", type: "B"))
        XCTAssertEqual(m.aircraftProfiles.count, 2)
    }

    // MARK: zero is not a speed, and unknown is not sea level

    func testACruiseSpeedOfZeroGivesNoMinutes() {
        for kts in [0, -5] {
            XCTAssertNil(AircraftProfile(callsign: "N1", cruiseKts: kts).usableCruiseKts)
        }
        XCTAssertEqual(AircraftProfile(callsign: "N1", cruiseKts: 120).usableCruiseKts, 120)
        for tas in [0, nil] as [Double?] {
            XCTAssertEqual(RouteGlideGapView.gapRow(fromNm: 10, toNm: 40, tas: tas), "NM 10–40 along the route · 30 NM")
        }
        XCTAssertEqual(RouteGlideGapView.gapRow(fromNm: 10, toNm: 40, tas: 120),
                       "NM 10–40 along the route · 30 NM · 15 min")
    }

    func testAnUnknownGroundElevationIsNotSeaLevel() {
        let here = Coord(lat: 39.0, lon: -105.5)
        let site = LZSiteFinder.Candidate(centre: Geo.point(from: here, bearingDeg: 90, distanceNm: 3), bearingDeg: 90,
                                          distanceNm: 3, runMetres: 900, runHeadingDeg: 0, score: 80,
                                          arrival: .comfortable, rules: [], coarseTerrain: false)
        func plan(_ ground: Double?) -> LZGlidePlan? {
            LZGlidePlanner.plan(from: here, altitudeFtMSL: 11_500, groundElevationFt: ground, candidate: site,
                                alternatives: [], glideRatio: 9, bestGlideKts: 68, windFromDeg: nil, windKts: nil)
        }
        XCTAssertNil(plan(nil))
        XCTAssertNil(plan(.nan))
        XCTAssertNotNil(plan(0), "a field at sea level is a known elevation")
    }

    // MARK: account

    func testAWrongPasswordIsNotCalledSignedOut() {
        let body = Data(#"{"error":"Incorrect email or password."}"#.utf8)
        XCTAssertEqual(AccountAPI.failure(status: 401, data: body, hadToken: false), .message("Incorrect email or password."))
        XCTAssertEqual(AccountAPI.failure(status: 401, data: body, hadToken: true), .unauthorized)
        // From `AccountAPI.failure`, only the server's own words are a `.message`. A refusal with no
        // readable body, and any 5xx, is "the server did not answer", which lets the pilot continue
        // without signing in.
        XCTAssertEqual(AccountAPI.failure(status: 401, data: Data(), hadToken: false), .badResponse)
        XCTAssertEqual(AccountAPI.failure(status: 500, data: Data(), hadToken: true), .badResponse)
        XCTAssertNil(AccountAPI.failure(status: 204, data: Data(), hadToken: true))
    }
}
