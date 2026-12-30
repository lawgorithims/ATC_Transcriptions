import XCTest
@testable import ATCTranscribe

/// Radar that stops arriving must say how old it is. Audit hazards-04.
@MainActor
final class AuditHazardsRadarTests: XCTestCase {

    private func maps(newest: Date) -> Data {
        let t = Int(newest.timeIntervalSince1970)
        return Data("""
        {"host":"file:///dev/null","radar":{"past":[{"path":"/a","time":\(t - 600)},{"path":"/b","time":\(t)}],
         "nowcast":[{"path":"/c","time":\(t + 600)}]}}
        """.utf8)
    }

    func testAFrameHeldAfterSignalLossStopsReadingNow() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let radar = RainViewerService()
        let good = maps(newest: start)
        // The tile addresses are local files, so the prefetch never touches the network.
        radar.clock = { start }
        radar.fetchMaps = { good }
        await radar.refresh()
        XCTAssertEqual(radar.frameLabel, "now")
        XCTAssertNil(radar.staleText)

        radar.fetchMaps = { nil }
        radar.clock = { start.addingTimeInterval(3_600) }
        await radar.refresh()
        XCTAssertNotNil(radar.tileTemplate, "the picture stays")
        XCTAssertFalse(radar.failed)
        XCTAssertEqual(radar.frameLabel, "−60 min")
        XCTAssertEqual(radar.staleMinutes, 60)
        XCTAssertEqual(radar.staleText, "Radar 60 min old")

        radar.clock = { start.addingTimeInterval(4_200) }
        radar.resetToNow()
        XCTAssertEqual(radar.frameLabel, "−70 min", "the live button cannot make an old frame current")

        let fresh = maps(newest: start.addingTimeInterval(4_200))
        radar.fetchMaps = { fresh }
        await radar.refresh()
        XCTAssertEqual(radar.frameLabel, "now")
        XCTAssertNil(radar.staleMinutes)
        radar.setEnabled(false)
    }

    func testTheMinuteTickAloneAgesTheLabel() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let radar = RainViewerService()
        let good = maps(newest: start)
        radar.clock = { start }
        radar.fetchMaps = { good }
        await radar.refresh()
        radar.clock = { start.addingTimeInterval(21 * 60) }
        radar.updateAge()
        XCTAssertEqual(radar.frameLabel, "−21 min")
        XCTAssertEqual(radar.staleMinutes, 21)
        radar.setEnabled(false)
    }
}
