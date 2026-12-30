import XCTest
import CoreLocation
@testable import ATCTranscribe

/// Plates and airspace change over at 09:01 UTC, once. The time was added twice, so an expired cycle read as
/// current until 18:02.
final class ChangeoverTests: XCTestCase {

    private func check(_ p: DataProvenance, _ name: String) throws {
        let day = try XCTUnwrap(p.expires, name)
        XCTAssertEqual(day.timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400), 0, "\(name): a plain UTC day")
        XCTAssertFalse(p.currency(asOf: day.addingTimeInterval(9 * 3600)).isExpired, "\(name) at 09:00Z")
        XCTAssertTrue(p.currency(asOf: day.addingTimeInterval(9 * 3600 + 60)).isExpired, "\(name) at 09:01Z")
    }

    func testPlates() throws {
        try check(Procedures.provenance, "Plates")
        XCTAssertEqual(Procedures.provenance.expires?.addingTimeInterval(9 * 3600 + 60), Procedures.expiryDate,
                       "the list and the Flight Bag name the same instant")
    }

    func testAirspace() throws {
        NavDatabase.primeAirspaceProvenance()
        try check(NavDatabase.airspaceProvenance, "Airspace")
    }
}

/// The nearest-airport list must not come back from the background with its old ranges and live DIRECT buttons.
@MainActor
final class NearestListFreshnessTests: XCTestCase {

    private func modelInFlight() -> AppModel {
        let m = AppModel()
        m.thermalSerious = true                        // keeps the live feeds off the network
        m.deviceLocation.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 42.47, longitude: -71.29), altitude: 1500,
                       horizontalAccuracy: 6, verticalAccuracy: 6, course: 90, speed: 60, timestamp: Date())])
        return m
    }

    func testGoingToTheBackgroundDropsTheList() async {
        let m = modelInFlight()
        await m.refreshNRST(weather: [:])
        XCTAssertNotNil(m.nrstAssessment)
        m.handleScenePhase(.inactive)
        XCTAssertNotNil(m.nrstAssessment, "Control Center is not leaving")
        m.handleScenePhase(.background)
        XCTAssertNil(m.nrstAssessment)
        await m.refreshNRST(weather: [:])
        XCTAssertNil(m.nrstAssessment, "and nothing ranks again until the app is back")
    }

    /// A pass that is ranking off the main actor. It can only finish once the test gives the main actor up.
    private func startedPass(_ m: AppModel) async -> Task<Void, Never> {
        let t = Task { await m.refreshNRST(weather: [:]) }
        for _ in 0..<1_000 where !m.nrstRefreshInFlight { await Task.yield() }
        XCTAssertTrue(m.nrstRefreshInFlight)
        return t
    }

    func testAPassThatStartedBeforeIsThrownAway() async {
        let m = modelInFlight()
        let late = await startedPass(m)
        m.clearNRSTAssessment()
        await late.value
        XCTAssertNil(m.nrstAssessment)
    }

    /// Away and straight back: the pilot is not left with an empty list until the next tick.
    func testComingBackDuringAPassRanksAgain() async {
        let m = modelInFlight()
        let late = await startedPass(m)
        m.clearNRSTAssessment()
        await m.refreshNRST(weather: [:])              // refused, one is running
        await late.value
        XCTAssertNotNil(m.nrstAssessment)
    }
}
