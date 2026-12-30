import XCTest
@testable import ATCTranscribe

@MainActor
final class AppUpdateTests: XCTestCase {
    private typealias R = AppUpdateRule
    private func have(_ v: String = "1.0.1", _ b: Int = 121, beta: Bool = false, os: String = "18.1.0") -> R.Installed {
        .init(version: v, build: b, isTestFlight: beta, os: os)
    }
    private func site(_ v: String, _ b: Int, _ channel: String = "TestFlight", note: String? = nil, os: String? = "17.0") -> R.Site {
        .init(version: v, build: b, minIOS: os, channel: channel, releaseNotes: note)
    }

    func testVersionsAreComparedAsNumbers() {
        for (a, b) in [("1.0.1", "1.0"), ("1.0.10", "1.0.9"), ("1.10", "1.9.9"), ("2", "1.99.99")] {
            XCTAssertTrue(R.isNewer(a, than: b), "\(a) \(b)")
            XCTAssertFalse(R.isNewer(b, than: a), "\(b) \(a)")
        }
        for (a, b) in [("1.0", "1.0.0"), ("", "1.0"), ("1.x", "1.0"), ("9.-1", "1.0"), ("1.0.1", "beta"), ("1..2", "1.0")] {
            XCTAssertFalse(R.isNewer(a, than: b), "\(a) \(b)")
        }
    }

    func testAStorePilotHearsOnlyOfWhatTheStoreHas() {
        XCTAssertNil(R.offer(installed: have(), store: nil, site: nil))
        XCTAssertNil(R.offer(installed: have(), store: .init(version: "1.0.1"), site: site("1.0.2", 130)))
        XCTAssertNil(R.offer(installed: have(), store: .init(version: "1.0"), site: nil), "ahead of the store")
        let o = R.offer(installed: have(), store: .init(version: "1.0.2"), site: site("1.0.2", 130, note: " Fixes minimums. "))
        XCTAssertEqual(o, AppUpdateOffer(source: .appStore, name: "1.0.2", note: "Fixes minimums."))
        XCTAssertNil(R.offer(installed: have(), store: .init(version: "1.0.2"), site: site("1.0.1", 121, note: "old"))?.note,
                     "a note about another version")
        XCTAssertNil(R.offer(installed: have(os: "17.6"), store: .init(version: "2.0", minimumOsVersion: "19.0"), site: nil),
                     "this device cannot install it")
    }

    func testATesterHearsOfTheNextBuild() {
        XCTAssertNil(R.offer(installed: have(beta: true), store: .init(version: "1.0"), site: site("1.0", 114)), "the site is behind")
        XCTAssertNil(R.offer(installed: have(beta: true), store: nil, site: site("1.0.1", 121)))
        XCTAssertEqual(R.offer(installed: have(beta: true), store: nil, site: site("1.0.1", 122))?.source, .testFlight)
        XCTAssertNil(R.offer(installed: have(beta: true), store: nil, site: site("1.0.1", 122, "AppStore")))
        XCTAssertNil(R.offer(installed: have("1.0.1", 1, beta: true), store: nil, site: site("1.0.1", 122)), "made in Xcode")
        XCTAssertEqual(R.offer(installed: have(beta: true), store: .init(version: "1.0.2"), site: site("1.0", 114))?.source, .appStore)
    }

    /// The two answers as they came on 2026-12-30.
    func testTheRealAnswersAreRead() {
        let store = Data(#"{"resultCount":1,"results":[{"trackName":"Obelisk EFB","version":"1.0","minimumOsVersion":"17.0","trackId":6784833874}]}"#.utf8)
        XCTAssertEqual(R.store(from: store), .init(version: "1.0", minimumOsVersion: "17.0"))
        let site = Data(#"{"platform":"ios","version":"1.0","build":114,"minIOS":"17.0","channel":"TestFlight","releaseNotes":null,"testflightUrl":"https://testflight.apple.com/join/REPLACE_ME","appStoreUrl":null,"releasedAt":"2026-11-08T01:25:13.978Z"}"#.utf8)
        XCTAssertEqual(R.site(from: site)?.build, 114)
        for bad in ["", "<html>", "[]", "{}", #"{"results":[]}"#] {
            XCTAssertNil(R.store(from: Data(bad.utf8)), bad)
            XCTAssertNil(R.site(from: Data(bad.utf8)), bad)
        }
    }

    // MARK: when it asks

    private final class Net { var asked = 0; var store: String?; var up = true }
    private func checker(_ d: UserDefaults, _ net: Net, _ i: AppUpdateRule.Installed) -> AppUpdateChecker {
        AppUpdateChecker(installed: i, defaults: d) { url in
            guard net.up else { net.asked += 1; return nil }
            guard url.host == "itunes.apple.com" else { return nil }
            net.asked += 1
            return net.store.map { Data(#"{"results":[{"version":"\#($0)"}]}"#.utf8) }
        }
    }

    func testItAsksOnceADayAndRemembersOffline() async throws {
        let d = try XCTUnwrap(UserDefaults(suiteName: "AppUpdateTests")); d.removePersistentDomain(forName: "AppUpdateTests")
        defer { d.removePersistentDomain(forName: "AppUpdateTests") }
        let net = Net(), t0 = Date(timeIntervalSince1970: 1_800_000_000)
        net.up = false
        let c = checker(d, net, have())
        await c.checkIfDue(now: t0)
        XCTAssertNil(c.offer)
        await c.checkIfDue(now: t0.addingTimeInterval(60))
        XCTAssertEqual(net.asked, 2, "both sites once, and not again a minute later")
        net.up = true; net.store = "1.0.2"; net.asked = 0
        await c.checkIfDue(now: t0.addingTimeInterval(4_000))
        XCTAssertEqual(c.offer?.name, "1.0.2")
        await c.checkIfDue(now: t0.addingTimeInterval(20_000))
        XCTAssertEqual(net.asked, 1)
        net.up = false
        XCTAssertEqual(checker(d, net, have()).offer?.name, "1.0.2", "a new launch without a signal")
        XCTAssertNil(checker(d, net, have("1.0.2", 130)).offer, "and gone once it is installed")
        await c.checkIfDue(now: t0.addingTimeInterval(200_000))
        XCTAssertEqual(c.offer?.name, "1.0.2", "no answer today does not take yesterday's back")
    }

    func testTheLinksAreOurs() {
        XCTAssertEqual(AppUpdateOffer(source: .appStore, name: "2", note: nil).url.host, "apps.apple.com")
        XCTAssertEqual(AppUpdateOffer(source: .testFlight, name: "2", note: nil).url.scheme, "itms-beta")
    }
}
