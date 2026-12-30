import XCTest
@testable import ATCTranscribe

/// The map engine draws a rotated globe wrongly, so the app must not be able to turn it.
@MainActor
final class NorthLockTests: XCTestCase {

    /// A pilot who had unlocked rotation in an earlier build must not keep a chart that turns.
    func testAnEarlierChoiceToUnlockIsNotUsed() {
        let key = "atc.map.northLock"
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertTrue(AppModel().northLocked)
        XCTAssertTrue(MapLibreChartView(store: ChartStore(library: ChartLibrary.shared), routeCoords: []).northLocked, "every other globe map is locked too")
    }
}
