import XCTest
@testable import ATCTranscribe

/// The version-gating behind the "What's new" popup — when it shows, what it shows, and that the
/// changelog itself is well-formed. Pure logic (no Bundle / UserDefaults), so it's deterministic.
final class WhatsNewTests: XCTestCase {

    private var builds: [Int] { WhatsNew.releaseNotes.map(\.build) }

    // MARK: entries(newerThan:upTo:)

    func testCatchUpShowsEverythingSinceZero() {
        // A tester whose baseline predates the feature (lastSeen 0) updating to the latest build sees
        // every documented build.
        let current = builds.max()!
        let shown = WhatsNew.entries(newerThan: 0, upTo: current).map(\.build)
        XCTAssertEqual(shown, builds, "a 0-baseline catch-up should list every release note ≤ current")
    }

    func testIncrementalUpdateShowsOnlyTheNewBuild() {
        // lastSeen = second-newest build, updating to newest → only the newest build's notes.
        let sorted = builds.sorted()                       // ascending
        let newest = sorted[sorted.count - 1]
        let prev = sorted[sorted.count - 2]
        XCTAssertEqual(WhatsNew.entries(newerThan: prev, upTo: newest).map(\.build), [newest])
    }

    func testAlreadySeenShowsNothing() {
        let current = builds.max()!
        XCTAssertTrue(WhatsNew.entries(newerThan: current, upTo: current).isEmpty)
    }

    func testUpToHidesNotYetInstalledBuilds() {
        // Running an OLDER build than the newest documented one must not surface the newer build's
        // notes (e.g. notes authored ahead of an upload).
        let sorted = builds.sorted()
        guard sorted.count >= 2 else { return XCTFail("need ≥2 release notes for this test") }
        let running = sorted[sorted.count - 2]             // second-newest = currently installed
        let shown = WhatsNew.entries(newerThan: 0, upTo: running).map(\.build)
        XCTAssertFalse(shown.contains(sorted.last!), "a build newer than the running one leaked")
        XCTAssertTrue(shown.allSatisfy { $0 <= running })
    }

    // MARK: autoShowEntries (the launch decision)

    func testOnboardingSuppressesPopup() {
        // A fresh install behind the download gate hasn't "changed" — no popup.
        XCTAssertTrue(WhatsNew.autoShowEntries(lastSeen: 0, current: builds.max()!, onboarding: true).isEmpty)
    }

    func testUpdatePastOnboardingShowsCatchUp() {
        XCTAssertFalse(WhatsNew.autoShowEntries(lastSeen: 0, current: builds.max()!, onboarding: false).isEmpty)
    }

    func testRelaunchDoesNotReshow() {
        let current = builds.max()!
        XCTAssertTrue(WhatsNew.autoShowEntries(lastSeen: current, current: current, onboarding: false).isEmpty)
    }

    func testDowngradeDoesNotReplayOldNotes() {
        let sorted = builds.sorted()
        let newest = sorted.last!, older = sorted[sorted.count - 2]
        // Seen the newest, now running an older build → nothing replays.
        XCTAssertTrue(WhatsNew.autoShowEntries(lastSeen: newest, current: older, onboarding: false).isEmpty)
    }

    func testDevBuildStaysDormant() {
        // A dev/Simulator build reports CFBundleVersion "1"; with no release note ≤ 1, the auto-popup
        // never fires (the changelog is still reachable via Settings / --whats-new).
        XCTAssertTrue(WhatsNew.autoShowEntries(lastSeen: 0, current: 1, onboarding: false).isEmpty)
    }

    // MARK: changelog hygiene

    func testReleaseNotesAreWellFormed() {
        XCTAssertFalse(WhatsNew.releaseNotes.isEmpty)
        // Strictly newest-first, unique, positive build numbers.
        let bs = builds
        XCTAssertEqual(bs, bs.sorted(by: >), "release notes must be ordered newest build first")
        XCTAssertEqual(Set(bs).count, bs.count, "duplicate build numbers")
        XCTAssertTrue(bs.allSatisfy { $0 > 0 })
        for note in WhatsNew.releaseNotes {
            XCTAssertFalse(note.headline.isEmpty)
            XCTAssertFalse(note.version.isEmpty)
            XCTAssertFalse(note.highlights.isEmpty, "build \(note.build) has no highlights")
            for h in note.highlights {
                XCTAssertFalse(h.icon.isEmpty)
                XCTAssertFalse(h.title.isEmpty)
                XCTAssertFalse(h.detail.isEmpty, "highlight \"\(h.title)\" has no detail")
            }
        }
    }

    /// Pin the concrete shipped contract (not just self-consistency) so a renumber or a dropped entry
    /// is caught, and so the dev-dormant guarantee (no note ≤ build 1) is explicit.
    func testConcreteChangelogContract() {
        XCTAssertEqual(builds, [123, 122, 121, 120, 119, 118, 116, 115, 114, 113, 112, 111, 110, 109, 108, 107, 106, 104, 103, 102, 101, 100, 99, 98, 97, 96, 95, 94, 93, 92, 91, 90, 88, 87, 77, 76, 75, 74, 73, 72, 71, 70, 69, 68, 66, 65, 64, 63, 62, 61, 60, 59, 58, 57, 56, 55, 54, 53, 51, 49, 47, 46, 45, 44, 43, 42, 41, 40, 39, 38, 37, 36, 35, 34, 33, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 18, 17, 16, 15, 14, 13, 12, 11, 10, 8], "the shipped build list changed — update the gate tests")
        XCTAssertEqual(WhatsNew.releaseNotes.first?.build, 123)
        XCTAssertTrue(builds.allSatisfy { $0 > 1 }, "the dev-dormant guarantee assumes no release note ≤ build 1")
    }

    /// A tester who skipped a build (lastSeen between two non-contiguous entries) gets every build
    /// after their baseline and not the one they were on — the half-open (lastSeen, current] interval.
    func testGapSkipCatchUp() {
        XCTAssertEqual(WhatsNew.entries(newerThan: 8, upTo: 12).map(\.build), [12, 11, 10])
        XCTAssertFalse(WhatsNew.entries(newerThan: 8, upTo: 12).map(\.build).contains(8))
        XCTAssertEqual(WhatsNew.entries(newerThan: 10, upTo: 12).map(\.build), [12, 11])   // 10 excluded
    }

    // MARK: - EFB-beta changelog filter

    /// `entries` stays pure over the whole array; the gate is applied one level up. This is the
    /// invariant that was briefly broken — filtering inside `entries` changed the meaning of a pure
    /// function and silently failed the three interval tests above.
    func testEntriesIsNotGateDependent() {
        XCTAssertEqual(WhatsNew.entries(newerThan: 8, upTo: 12).map(\.build), [12, 11, 10],
                       "entries() must remain the pure (lastSeen, current] interval over the FULL log, "
                       + "independent of Features.transcription")
    }

    /// What an upgrading tester is auto-shown. In the EFB-only build the catch-up must not replay
    /// pre-beta history, because almost all of it describes the hidden half of the product.
    func testAutoShowCatchUpRespectsTheEFBBetaFloor() {
        let shown = WhatsNew.autoShowEntries(lastSeen: 90, current: 110, onboarding: false).map(\.build)
        if Features.transcription {
            XCTAssertTrue(shown.contains(109), "a transcription build should still catch up on 109")
            XCTAssertGreaterThan(shown.count, 1)
        } else {
            XCTAssertEqual(shown, [110],
                           "an EFB-only build upgrading from build 90 must show ONLY the beta note — "
                           + "otherwise first launch auto-presents twenty builds of transcription notes")
        }
    }

    /// The full log is what Settings → About renders; `visibleReleaseNotes` is what it SHOULD render.
    func testVisibleReleaseNotesRespectsTheGate() {
        let visible = WhatsNew.visibleReleaseNotes.map(\.build)
        if Features.transcription {
            XCTAssertEqual(visible, WhatsNew.releaseNotes.map(\.build))
        } else {
            XCTAssertEqual(visible, [123, 122, 121, 120, 119, 118, 116, 115, 114, 113, 112, 111, 110])
            XCTAssertFalse(visible.contains(109))
        }
        XCTAssertFalse(visible.isEmpty, "the changelog must never render empty — a beta note must exist "
                       + "at or above WhatsNew.efbBetaFirstBuild")
    }

    /// The beta note must actually say what changed, since it is the ONLY note an EFB-only tester sees.
    func testTheBetaNoteExistsAndNamesTheChange() throws {
        let note = try XCTUnwrap(WhatsNew.releaseNotes.first { $0.build == WhatsNew.efbBetaFirstBuild })
        XCTAssertFalse(note.highlights.isEmpty)
        let text = (note.headline + note.highlights.map { $0.title + $0.detail }.joined()).lowercased()
        XCTAssertTrue(text.contains("transcription"),
                      "the beta note is the only changelog entry an EFB-only tester sees, so it has to "
                      + "explain that the radio side is put away rather than leave them hunting for it")
    }

    /// The persisted baseline only moves forward, so a downgrade reinstall can't replay an old log.
    func testBaselineNeverMovesBackwards() {
        XCTAssertEqual(WhatsNew.advancedBaseline(stored: 12, current: 11), 12)   // downgrade: held
        XCTAssertEqual(WhatsNew.advancedBaseline(stored: 11, current: 12), 12)   // update: advances
        XCTAssertEqual(WhatsNew.advancedBaseline(stored: 0, current: 8), 8)      // fresh: seeds current
    }
}
