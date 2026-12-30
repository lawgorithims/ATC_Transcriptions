import XCTest
@testable import ATCTranscribe

/// The missed-approach hold is entered from the missed approach, never from the far side of the runway.
final class AuditMinimaHoldTests: XCTestCase {

    /// KBIL ILS Y RWY 10L, as coded in cycle 2613: the runway and climb legs carry no position.
    private func billings(feeder: String = "CF", course: Double? = 302) -> [CIFPLeg] {
        func leg(_ seq: Int, _ fix: String, _ c: Coord?, _ type: String, _ course: Double?, _ desc: String = "", turn: String = "") -> CIFPLeg {
            CIFPLeg(seq: seq, fix: fix, coord: c, legType: type, course: course, altitude: "", wpDesc: desc, turnDirection: turn)
        }
        let bil = Coord(lat: 45.808542, lon: -108.624708)
        return [leg(20, "HEXOS", Coord(lat: 45.8494, lon: -108.7300), "CF", 98, "E  F"),
                leg(30, "RW10L", nil, "CF", 98, "G  M"),
                leg(40, "", nil, "CA", 98),
                leg(50, "BIL", bil, feeder, course),
                leg(60, "BIL", bil, "HM", 303, turn: "R")]
    }
    private func hold(_ legs: [CIFPLeg], variation: Double? = 9, runways: [CIFPRunway] = []) -> ApproachHold? {
        ApproachHolds.missedApproachHold(in: ApproachHolds.resolve(
            legs: legs, missedSeqs: [40, 50, 60], arrivingFrom: Coord(lat: 45, lon: -109),
            variation: { _ in variation }, runways: runways))
    }

    func testThePublishedCourseIntoTheFixDecidesTheEntry() {
        XCTAssertEqual(hold(billings())?.entry, .direct)
        XCTAssertEqual(hold(billings())?.arrivingFrom, "published course 302°")
        XCTAssertEqual(hold(billings(), variation: nil)?.entry, .direct, "two magnetic courses need no variation")
    }

    func testWithNoCourseAndNoRunwayPositionThereIsNoEntry() {
        let h = hold(billings(feeder: "DF", course: nil))
        XCTAssertNotNil(h)
        XCTAssertNil(h?.entry, "HEXOS is on final, not on the missed approach")
        XCTAssertFalse(h?.arrivingFrom.contains("HEXOS") ?? true)
    }

    func testTheRunwayThresholdIsUsedWhenItIsKnown() {
        let threshold = CIFPRunway(designator: "RW10L", coord: Coord(lat: 45.8127, lon: -108.5560), bearingMag: 98, lengthFt: 10_518)
        let h = hold(billings(feeder: "DF", course: nil), runways: [threshold])
        XCTAssertEqual(h?.arrivingFrom, "RW10L")
        XCTAssertEqual(h?.entry, h?.pattern.entry(arrivingFrom: threshold.coord, magneticVariation: 9))
    }
}
