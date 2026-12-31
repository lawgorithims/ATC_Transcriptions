import Foundation
@testable import ATCTranscribe

/// Every `AppModel` that a test makes goes on asking for live weather and TFRs. Late in a full run several hundred requests
/// wait in the shared queue and keep the main thread busy, so a test that watches the clock or the screen fails for nothing
/// the app does: the app has one model, and a handful of requests. Such a test holds them back while it runs.
@MainActor enum QuietQueue {
    private static var held: [NetworkActivity.Category] = []

    static func begin() {
        let q = NetworkActivity.shared
        held = NetworkActivity.Category.allCases.filter { $0 != .charts && !q.isPaused($0) }
        for c in held { q.setPaused(c, true) }
    }

    static func end() {
        for c in held { NetworkActivity.shared.setPaused(c, false) }
        held = []
    }
}
