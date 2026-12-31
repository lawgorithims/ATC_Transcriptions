import Combine
import XCTest
@testable import ATCTranscribe

/// The whole engine listener on simulated run-ups and flights (`EngineSim.swift`): microphone, clock,
/// analysis, mag check. Each test pins something that was wrong, or would be easy to break:
///  - the mag check read BOTH wrong in 460 of 480 simulated checks (it locked onto half or double the RPM);
///  - it took the tap for the switch, so a mag that stays live could hide behind the other mag's drop;
///  - listening stopped after about 10 minutes, because every duty cycle counted as a failed start;
///  - in-flight alerts were false on a third or more of first flights, so this build must not make any.
@MainActor
final class EngineListenerFlightTests: XCTestCase {
    typealias Position = MagCheckAssist.Position

    override func setUp() async throws {
        let key = EngineListener.inFlightKey, before = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        addTeardownBlock { UserDefaults.standard.set(before, forKey: key) }
    }

    /// `otherIdle`: a twin, and the RPM of its other engine.
    private func cockpit(_ kind: SimEngine.Kind = SimEngine.o360, seed: UInt64 = 1, tailpipes: Int = 1, rpm: Double? = nil,
                         otherIdle: Double? = nil, inFlightAllowed: Bool = false) -> SimCockpit {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EngineFlight-\(UUID().uuidString)", isDirectory: true)
        let engine = SimEngine(kind, seed: seed, tailpipes: tailpipes, rpm: rpm ?? 0.37 * Double(kind.spec.rpmMax))
        let other = otherIdle.map { SimEngine(kind, seed: seed + 500_000, tailpipes: tailpipes, rpm: $0) }
        other?.power = 0.12
        other?.wind = 0         // the first engine has it already
        let c = SimCockpit(engine, other: other, store: PowerplantBaselineStore(directory: dir), inFlightAllowed: inFlightAllowed)
        addTeardownBlock { @MainActor in
            c.listener.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }
        return c
    }

    private func judged(_ c: SimCockpit) -> Bool {
        switch c.listener.assessment {
        case .normal, .differsFromBaseline: return true
        case .noAssessment, nil: return false
        }
    }

    private func savedFiles(_ c: SimCockpit) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: c.store.directory.path).count) ?? 0
    }

    // MARK: - A run-up

    private func guide(_ c: SimCockpit) -> MagCheckGuide { MagCheckGuide(c.listener, c.aircraft.powerplant ?? PowerplantSpec()) }

    /// RPM on BOTH: about where every run-up is.
    private func runUpRPM(_ c: SimCockpit) -> Double { 0.67 * Double(c.engine.kind.spec.rpmMax) }

    /// The sheet opens at idle, and then the throttle goes to run-up RPM.
    private func open(_ c: SimCockpit) {
        c.engine.power = 0.12
        c.engine.rpmTarget = 0.37 * Double(c.engine.kind.spec.rpmMax)
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(3)
        c.engine.power = 0.35
        c.engine.rpmTarget = runUpRPM(c)
        c.run(4)
    }

    /// Tap `p`, turn the switch to it `lag` seconds later (before the tap, when negative), and hold until it is
    /// read, tapping it again when the screen asks for that. Returns the seconds it took.
    @discardableResult
    private func check(_ c: SimCockpit, _ p: Position, _ rpm: Double, dead: Int? = nil, lag: Double = 0.6) -> Double {
        func turn() { c.engine.rpmTarget = rpm; c.engine.deadCylinder = dead }
        if lag < 0 { turn(); c.run(-lag) }
        c.listener.selectMag(p)
        XCTAssertEqual(c.listener.magPosition, p, "the tap counts")
        var held = lag > 0 ? c.run(lag) : 0
        turn()
        while held < 40 && c.listener.magPosition == p && !c.listener.magHeld {
            if guide(c).isNext(p) { c.listener.selectMag(p) }
            held += c.run(1) { c.listener.magHeld || c.listener.magPosition != p }
        }
        return held
    }

    /// The whole check: BOTH, a mag, BOTH, the other mag, BOTH, half a second between them, and the result. `left`
    /// and `right` are RPM drops, `dead` cylinders that do not fire on that mag. Returns the longest hold.
    @discardableResult
    private func runUp(_ c: SimCockpit, left: Double, right: Double, rightFirst: Bool = false, lag: Double = 0.6,
                       dead: [Position: Int] = [:]) -> Double {
        let both = runUpRPM(c), drops: [Position: Double] = [.left: left, .right: right]
        open(c)
        var longest = 0.0
        for mag in rightFirst ? [Position.right, .left] : [.left, .right] {
            longest = max(longest, check(c, .both, both, lag: lag))
            c.run(0.5)
            longest = max(longest, check(c, mag, both - (drops[mag] ?? 0), dead: dead[mag], lag: lag))
            c.run(0.5)
        }
        return max(longest, lastBoth(c, both, lag: lag))
    }

    /// BOTH after the second mag, which ends the check. A pilot who turns the switch long before tapping sees the
    /// result first.
    @discardableResult
    private func lastBoth(_ c: SimCockpit, _ rpm: Double, lag: Double = 0.6) -> Double {
        XCTAssertNil(c.listener.magSummary, "both mags are read, and BOTH after them is not")
        c.engine.deadCylinder = nil
        c.engine.rpmTarget = lag < 0 ? rpm : c.engine.rpmTarget
        c.run(max(-lag, 0)) { c.listener.magSummary != nil }
        let held = c.listener.magSummary == nil ? check(c, .both, rpm, lag: max(lag, 0.1)) : 0
        XCTAssertEqual(c.listener.magSummary?.closing, .back, guide(c).text)
        c.run(0.6)
        return held
    }

    private func assertDrops(_ c: SimCockpit, _ left: Double, _ right: Double, within: Double = 25, _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let s = c.listener.magSummary else {
            return XCTFail("\(what): no result, \(guide(c).text)", file: file, line: line)
        }
        XCTAssertEqual(s.left.drop, left, accuracy: within, "\(what): left drop", file: file, line: line)
        XCTAssertEqual(s.right.drop, right, accuracy: within, "\(what): right drop", file: file, line: line)
    }

    private func assertEmpty(_ c: SimCockpit, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(c.listener.magSummary, what, file: file, line: line)
        XCTAssertNil(c.listener.magComb, what, file: file, line: line)
        XCTAssertNil(c.listener.magPosition, what, file: file, line: line)
        XCTAssertEqual(c.listener.magRPM, [nil, nil, nil], what, file: file, line: line)
    }

    // MARK: - The mag check: what it finds

    /// The sound of the IO-550 and the GTSIO-520 here also fits half or 3/4 of the RPM: a search from idle to
    /// redline alone reads their BOTH wrong.
    func testHealthyMagCheckOnEveryEngineType() {
        let seeds: [UInt64] = [10, 11, 155, 13, 1_007, 15, 278]
        for (i, kind) in SimEngine.fleet.enumerated() {
            let c = cockpit(kind, seed: seeds[i], tailpipes: 2 - i % 2)
            let hold = runUp(c, left: 75, right: 100)
            assertDrops(c, 75, 100, kind.name)
            XCTAssertEqual(c.listener.magSummary?.findings, [], "\(kind.name): nothing is wrong with it")
            XCTAssertLessThan(hold, 9, "\(kind.name): the pilot should not have to hold a position for long")
        }
    }

    /// The switch on LEFT brings no drop (the right mag stays live), and on RIGHT too much. On the plainest
    /// engine and two that are easy to misread, one of them geared.
    func testBadMagsAreFound() {
        for (kind, seed) in [(SimEngine.fleet[0], UInt64(30)), (SimEngine.fleet[2], 155), (SimEngine.fleet[4], 1_007)] {
            let c = cockpit(kind, seed: seed, tailpipes: 2)
            runUp(c, left: 0, right: 230)
            assertDrops(c, 0, 230, kind.name)
            let findings = c.listener.magSummary?.findings ?? []
            XCTAssertTrue(findings.contains(.noDrop(.left)), "\(kind.name): a live mag; got \(findings)")
            // The limits are for direct drive. A geared engine's crankshaft turns much faster.
            XCTAssertEqual(findings.contains { if case .dropExceeds(.right, _) = $0 { return true }; return false },
                           kind.spec.gearRatio == 1, "\(kind.name): over the limit; got \(findings)")
        }
    }

    /// On these airplanes a mag that stays live also fits 3/4 of its RPM, which would be a drop of 450.
    func testALiveMagIsNotReadAtThreeQuarters() {
        for seed in [UInt64(20_077), 21_170] {
            let c = cockpit(SimEngine.fleet[1], seed: seed, tailpipes: 2)
            runUp(c, left: 0, right: 90)
            assertDrops(c, 0, 90, "airplane \(seed)")
            XCTAssertEqual(c.listener.magSummary?.findings.contains(.noDrop(.left)), true)
        }
    }

    /// Lower than any mag should go, so the search has to look below where a mag usually is. On the last three
    /// airplanes 1.5 times the RPM fits the sound about as well, and that would be a healthy drop of 30 to 40.
    func testADropOfAThirdIsFound() {
        for (kind, seed, tailpipes) in [(0, UInt64(35), 1), (1, 303, 2), (3, 306, 2), (4, 312, 2)] {
            let c = cockpit(SimEngine.fleet[kind], seed: seed, tailpipes: tailpipes), drop = 0.345 * runUpRPM(c)
            runUp(c, left: 60, right: drop)
            assertDrops(c, 60, drop, "\(c.engine.kind.name), airplane \(seed)")
        }
    }

    /// The other engine of a twin idles at about 2/3 of run-up RPM. On these airplanes it used to be taken for the
    /// mag, so a live one passed for a mag with a very deep drop.
    func testTheIdlingEngineOfATwinIsNotTakenForAMag() {
        for (kind, seed, tailpipes) in [(2, UInt64(4), 1), (3, 2, 1), (4, 7, 2)] {
            let kind = SimEngine.fleet[kind]
            let c = cockpit(kind, seed: seed, tailpipes: tailpipes, otherIdle: 0.444 * Double(kind.spec.rpmMax))
            runUp(c, left: 90, right: 0)
            assertDrops(c, 90, 0, "twin, \(kind.name)")
            XCTAssertEqual(c.listener.magSummary?.findings.contains(.noDrop(.right)), true)
        }
    }

    /// One plug does not fire on RIGHT. The RPM drop alone looks fine.
    func testAnUnfiredCylinderShowsAsRougher() throws {
        let c = cockpit(seed: 71)
        c.engine.wind = 0.05        // in more wind than this it is found less and less often
        runUp(c, left: 90, right: 110, dead: [.right: 1])
        let s = try XCTUnwrap(c.listener.magSummary)
        XCTAssertTrue(MagCheckWords.isRougher(.right, s), "got \(s.findings)")
        XCTAssertFalse(MagCheckWords.isRougher(.left, s))
        let comb = try XCTUnwrap(c.listener.magComb)
        XCTAssertGreaterThan(comb.riseDB[Position.right.rawValue], comb.riseDB[Position.left.rawValue] + 4)
    }

    /// Fouled plugs come in pairs, and then the mags look the same as each other.
    func testAFouledPlugOnEachMagIsFound() throws {
        let c = cockpit(seed: 72)
        c.engine.wind = 0.05
        runUp(c, left: 100, right: 110, dead: [.left: 0, .right: 1])
        let s = try XCTUnwrap(c.listener.magSummary)
        XCTAssertTrue(MagCheckWords.isRougher(.left, s) && MagCheckWords.isRougher(.right, s), "got \(s.findings)")
        XCTAssertEqual(c.listener.magComb?.isBothRougher, true)
    }

    /// The loudest peaks do not fit in the microphone. RPM still reads right, so a loud airplane still gets
    /// its drops, but the tones do not, so the result must not say anything about them.
    func testATooLoudCabinStillGetsTheDrops() throws {
        let c = cockpit(seed: 71)
        c.engine.wind = 0.05
        c.mic.fullScale = 0.1           // the loudest peaks at run-up are 0.25
        open(c)
        XCTAssertEqual(c.listener.latest?.clipped, true)
        c.listener.endMagCheck()
        runUp(c, left: 90, right: 240, dead: [.right: 1])
        assertDrops(c, 90, 240, "too loud")
        let s = try XCTUnwrap(c.listener.magSummary)
        XCTAssertEqual(c.listener.magComb?.isCompared, false)
        XCTAssertFalse(MagCheckWords.isRougher(.left, s) || MagCheckWords.isRougher(.right, s), "got \(s.findings)")
        XCTAssertTrue(MagCheckWords.isDropOut(.right, s))
    }

    // MARK: - The mag check: the tap is not the switch

    /// The listener cannot see the switch, so the tap and the key may come in either order, seconds apart.
    func testTheTapAndTheSwitchNeedNotAgree() {
        for (i, lag) in [-5.0, 5].enumerated() {
            let c = cockpit(seed: UInt64(50 + i))
            runUp(c, left: 75, right: 95, lag: lag)
            assertDrops(c, 75, 95, "switch \(lag) s after the tap")
            XCTAssertEqual(c.listener.magSummary?.findings, [], "switch \(lag) s after the tap")
        }
    }

    /// LEFT brings no drop, so its check mark takes long, and the pilot goes on to RIGHT without waiting for it.
    /// That drop is not LEFT's, or the live mag would pass.
    func testALateDropIsNotTakenForTheMag() {
        let c = cockpit(seed: 52), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        c.listener.selectMag(.left)
        c.run(7)
        XCTAssertEqual(c.listener.magWait, .noDrop, "the screen says so while it waits")
        c.engine.rpmTarget = both - 95
        c.run(12)
        XCTAssertEqual(c.listener.magWait, .fellLate)
        XCTAssertNil(c.listener.magRPM[1])
        XCTAssertTrue(guide(c).isNext(.left), "the pilot has to say that the switch is on LEFT")
        c.engine.rpmTarget = both
        c.run(2)
        check(c, .left, both)
        XCTAssertTrue(guide(c).text.hasPrefix("No drop on LEFT."), guide(c).text)
        check(c, .both, both)
        check(c, .right, both - 95)
        lastBoth(c, both)
        assertDrops(c, 0, 95, "a live mag")
        XCTAssertEqual(c.listener.magSummary?.findings.contains(.noDrop(.left)), true)
    }

    /// LEFT drops, and before it is read the pilot taps RIGHT and turns the switch seconds later. RIGHT brings no
    /// drop. It must not get LEFT's, or a live mag passes.
    func testAMagDoesNotGetTheDropOfTheOtherOne() {
        for (i, lag) in [3.0, 5].enumerated() {
            let c = cockpit(seed: UInt64(90 + i)), both = runUpRPM(c)
            open(c)
            check(c, .both, both)
            c.listener.selectMag(.left)
            c.run(0.6)
            c.engine.rpmTarget = both - 90
            c.run(2)
            XCTAssertFalse(c.listener.magHeld)
            if i == 1 { c.listener.selectMag(.right); c.run(0.4) }      // a double tap
            check(c, .right, both, lag: lag)
            XCTAssertTrue(guide(c).text.hasPrefix("No drop on RIGHT."), guide(c).text)
            check(c, .both, both)
            check(c, .left, both - 90)
            lastBoth(c, both)
            assertDrops(c, 90, 0, "switch \(lag) s after the tap")
            XCTAssertEqual(c.listener.magSummary?.findings.contains(.noDrop(.right)), true)
        }
    }

    /// LEFT is tapped by mistake, and then RIGHT takes about 11 seconds. The pilot taps it every 1.5 seconds until
    /// it is read. Sound from before a tap is dropped, but not when the tap changes nothing.
    func testTappingAgainAndAgainDoesNotStopTheReading() {
        let c = cockpit(seed: 92), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        c.listener.selectMag(.left)
        c.run(1)
        c.listener.selectMag(.right)
        c.run(0.6)
        c.engine.rpmTarget = both - 90
        for _ in 0..<10 where !c.listener.magHeld {
            c.listener.selectMag(.right)
            c.run(1.5) { c.listener.magHeld }
        }
        XCTAssertTrue(c.listener.magHeld, guide(c).text)
        XCTAssertEqual(Double(c.listener.magRPM[Position.right.rawValue] ?? 0), both - 90, accuracy: 15)
    }

    /// A healthy mag can drop by about as much as RPM wanders around BOTH. That has not fallen late.
    func testASmallDropNeedsNoSecondTap() {
        for seed in UInt64(93)...98 {
            let c = cockpit(seed: seed), both = runUpRPM(c)
            open(c)
            check(c, .both, both)
            c.listener.selectMag(.left)
            c.run(0.6)
            c.engine.rpmTarget = both - 37
            c.run(20) { c.listener.magHeld || self.guide(c).isNext(.left) }
            XCTAssertTrue(c.listener.magHeld, "airplane \(seed): \(guide(c).text)")
        }
    }

    /// LEFT drops too much, and the switch is only 2.5 seconds on it. What comes after is not LEFT.
    func testAMagLeftEarlyIsNotRead() {
        for (i, next) in [0.0, 60].enumerated() {
            let c = cockpit(seed: UInt64(54 + i)), both = runUpRPM(c)
            open(c)
            check(c, .both, both)
            c.listener.selectMag(.left)
            c.run(0.5)
            c.engine.rpmTarget = both - 230
            c.run(2.5)
            c.engine.rpmTarget = both - next            // back to BOTH, or on to RIGHT
            c.run(10)
            XCTAssertEqual(c.listener.magWait, .leftEarly, "then \(next) below BOTH")
            XCTAssertNil(c.listener.magRPM[1])
            check(c, .left, both - 230, lag: -1)
            check(c, .both, both)
            check(c, .right, both - 60)
            lastBoth(c, both)
            assertDrops(c, 230, 60, "then \(next) below BOTH")
        }
    }

    /// Each mag is compared with the BOTH right before it, so a tap on a mag waits until BOTH is read, and does
    /// not disturb that reading. Straight from one mag to the other is not possible either.
    func testAMagNeedsABothOfItsOwn() {
        let c = cockpit(seed: 86), both = runUpRPM(c)
        open(c)
        c.listener.selectMag(.left)
        XCTAssertNil(c.listener.magPosition)
        for (mag, other) in [(Position.left, Position.right), (.right, .left)] {
            c.listener.selectMag(.both)
            c.run(2.5)
            XCTAssertFalse(c.listener.canSelectMag(mag))
            c.listener.selectMag(mag)
            XCTAssertEqual(c.listener.magPosition, .both)
            c.run(3)
            XCTAssertTrue(c.listener.magHeld, "5 s on BOTH is enough")
            check(c, mag, both - 80)
            if mag == .left {
                XCTAssertFalse(c.listener.canSelectMag(other), "BOTH comes in between")
                c.listener.selectMag(other)
                XCTAssertEqual(c.listener.magPosition, mag)
                c.engine.rpmTarget = both
                c.run(2)
            }
        }
        lastBoth(c, both)
        assertDrops(c, 80, 80, "each with its own BOTH")
    }

    /// The switch is still on LEFT when BOTH is tapped, or the throttle has moved. Only the pilot knows which.
    func testANewBothHasToMatchTheLastOne() {
        let c = cockpit(seed: 87), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        check(c, .left, both - 75)
        c.run(1)
        c.listener.selectMag(.both)
        c.run(12)
        XCTAssertEqual(c.listener.magWait, .notBack, "still on LEFT")
        c.engine.rpmTarget = both
        c.run(8) { c.listener.magHeld }
        XCTAssertTrue(c.listener.magHeld, "the switch is there now, or the pilot has set the throttle back")
        XCTAssertNil(c.listener.magRPM[1], "so LEFT has to be read again")
        XCTAssertEqual(c.listener.magAgain, .left)
        XCTAssertTrue(guide(c).text.contains("so LEFT has to be read again"), guide(c).text)

        let lower = both - 90           // the throttle, this time
        check(c, .left, both - 75)
        c.run(1)
        c.listener.selectMag(.both)
        c.engine.rpmTarget = lower
        c.run(8)
        XCTAssertEqual(c.listener.magWait, .notBack)
        c.listener.selectMag(.both)
        c.run(8) { c.listener.magHeld }
        XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), lower, accuracy: 25, "tapped again, it is BOTH")
        XCTAssertNil(c.listener.magRPM[1], "LEFT's drop may have been the throttle")
        check(c, .right, lower - 100)
        check(c, .both, lower)
        check(c, .left, lower - 75)
        lastBoth(c, lower)
        assertDrops(c, 75, 100, "at the new throttle setting")
    }

    /// BOTH is tapped before the throttle is up. A mag drops little at idle, so a bad one would pass. This engine
    /// is recognized as idling; the next test has some that are not.
    func testBothAtIdleIsNotARunUp() {
        let c = cockpit(seed: 85)
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(3)
        c.listener.selectMag(.both)
        c.run(8)
        XCTAssertEqual(c.listener.magWait, .tooLow)
        XCTAssertTrue(guide(c).text.contains("too low for a run-up"), guide(c).text)
        XCTAssertNil(c.listener.magRPM[0])
        c.engine.power = 0.35
        c.engine.rpmTarget = runUpRPM(c)
        c.run(10) { c.listener.magHeld }
        XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), runUpRPM(c), accuracy: 25, "no second tap is needed")
    }

    /// Idle can be taken for a run-up: 1.5 or 2 times its RPM could be one, and fits the sound about as well (14% of
    /// the simulated airplanes at 1,000 RPM, more below). A pilot who then opens the throttle and does what the
    /// screen says must still end up with the right BOTH.
    func testAMisreadIdleIsCorrectedOnceTheThrottleIsUp() {
        let planes: [(kind: Int, seed: UInt64, tailpipes: Int)] = [(0, 704, 1), (1, 739, 1), (2, 702, 1), (3, 706, 1), (4, 709, 1), (6, 700, 2)]
        var misread = 0
        for plane in planes {
            let c = cockpit(SimEngine.fleet[plane.kind], seed: plane.seed, tailpipes: plane.tailpipes)
            XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
            c.run(3)
            c.listener.selectMag(.both)
            c.run(8)
            if c.listener.magHeld { misread += 1 }
            c.engine.power = 0.35
            c.engine.rpmTarget = runUpRPM(c)
            c.run(6)
            var waited = 0.0
            while waited < 30 && !(c.listener.magHeld && c.listener.magPosition == .both) {
                if guide(c).isNext(.both) { c.listener.selectMag(.both) }
                waited += c.run(1) { c.listener.magHeld }
            }
            XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), runUpRPM(c), accuracy: 25, "\(c.engine.kind.name): \(guide(c).text)")
        }
        XCTAssertGreaterThan(misread, 2, "none of these is misread any more, so the test proves nothing: pick others")
    }

    /// The throttle moves after BOTH is read. The mags must not be compared with that BOTH, nor with one the app
    /// picks for itself: the screen asks for another tap.
    func testMovingTheThrottleAsksForBothAgain() {
        for (i, rpm) in [1_950.0, 1_620].enumerated() {
            let c = cockpit(seed: UInt64(84 + i))
            open(c)
            check(c, .both, 1_800)
            XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), 1_800, accuracy: 25)
            c.engine.rpmTarget = rpm
            c.run(rpm > 1_800 ? 6 : 30)     // lower may be the switch, turned before the tap: at least 20 s to tap
            XCTAssertEqual(c.listener.magRestart, .rpmChanged, "then \(rpm) RPM")
            assertEmpty(c, "then \(rpm) RPM")
            check(c, .both, rpm)
            XCTAssertNil(c.listener.magRestart)
            XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), rpm, accuracy: 25)
        }
        // A throttle that creeps up while a mag is held: its drop would come out too small.
        let c = cockpit(seed: 86)
        open(c)
        check(c, .both, 1_800)
        c.listener.selectMag(.left)
        c.engine.rpmTarget = 1_860
        c.run(20)
        XCTAssertEqual(c.listener.magRestart, .rpmChanged, "faster than BOTH on a mag")
    }

    /// RIGHT does not fire, so the engine quits on it. The pilot turns back to BOTH, and the engine catches. The first version told the pilot to turn the
    /// switch to RIGHT again, and now and then that the LEFT mag may be staying live.
    func testAnEngineThatQuitsOnAMagIsNotSentBackToIt() {
        for (i, kind) in SimEngine.fleet.enumerated() {
            for tapsFirst in [false, true] {
                let c = cockpit(kind, seed: UInt64(150 + i), tailpipes: 1 + i % 2), both = runUpRPM(c)
                open(c)
                check(c, .both, both); check(c, .left, both - 80); check(c, .both, both)
                c.engine.settling = 2.5; c.engine.power = 0; c.engine.rpmTarget = 0
                if tapsFirst { c.listener.selectMag(.right) }
                c.run(0.7)
                if !tapsFirst { c.listener.selectMag(.right) }
                c.run(2)
                c.engine.settling = 0.7; c.engine.power = 0.35; c.engine.rpmTarget = both
                c.run(15)
                XCTAssertTrue(guide(c).text.contains("If the engine quit, stop the check: RIGHT does not fire, or the switch was on OFF."), "\(kind.name): \(guide(c).text)")
                XCTAssertNil(c.listener.magRPM[2], "\(kind.name): RIGHT was not read")
                check(c, .both, both)
                XCTAssertTrue(guide(c).text.contains("If the engine quit or ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF."), "\(kind.name): \(guide(c).text)")
            }
        }
    }

    /// The same, and the pilot turns the switch and does not tap yet. The page sent the switch back to RIGHT, and after 25 seconds to BOTH, "set run-up RPM": it
    /// never spoke of an engine that stopped.
    func testAnEngineThatQuitsBeforeTheTap() {
        for (i, kind) in SimEngine.fleet.enumerated() {
            for comesBack in [nil, 1.0, 2.0] as [Double?] {
                let c = cockpit(kind, seed: UInt64(190 + i), tailpipes: 1 + i % 2), both = runUpRPM(c), what = "\(kind.name), \(comesBack.map { "\($0) s" } ?? "stopped")"
                open(c)
                check(c, .both, both); check(c, .left, both - 80); check(c, .both, both)
                c.engine.settling = 2.5; c.engine.power = 0; c.engine.rpmTarget = 0
                c.run(comesBack ?? 0)
                if comesBack != nil { c.engine.settling = 0.7; c.engine.power = 0.35; c.engine.rpmTarget = both }
                c.run(10) { self.guide(c).text.contains("quit") }
                XCTAssertTrue(guide(c).text.contains("ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF."), "\(what): \(guide(c).text)")
                XCTAssertTrue(guide(c).needsAttention, what)
                guard comesBack == nil else { continue }
                c.run(30) {
                    XCTAssertTrue(self.guide(c).text.contains("quit"), "\(what): \(self.guide(c).text)")
                    return c.listener.magRestart != nil
                }
                XCTAssertEqual(c.listener.magRestart, .fellFar, what)
                XCTAssertTrue(guide(c).text.contains("RPM fell very far on RIGHT. If the engine quit"), "\(what): \(guide(c).text)")
                XCTAssertTrue(guide(c).text.contains("If it has stopped on the ground, turn the switch to OFF."), "\(what): \(guide(c).text)")
            }
        }
    }

    /// The pilot turns back to BOTH with the engine still turning, and taps RIGHT only then. RIGHT does not fire, and it was "No drop on RIGHT": the LEFT mag
    /// was to blame.
    func testATapAfterTheEngineQuitIsNotNoDrop() {
        for (i, kind) in SimEngine.fleet.enumerated() {
            let c = cockpit(kind, seed: UInt64(210 + i), tailpipes: 1 + i % 2), both = runUpRPM(c)
            open(c)
            check(c, .both, both); check(c, .left, both - 80); check(c, .both, both)
            c.engine.settling = 2.5; c.engine.power = 0; c.engine.rpmTarget = 0
            c.run(1.5)
            c.engine.settling = 0.7; c.engine.power = 0.35; c.engine.rpmTarget = both
            c.run(3)
            c.listener.selectMag(.right)
            c.run(15) { c.listener.magHeld }
            XCTAssertFalse(c.listener.magHeld, "\(kind.name): \(guide(c).text)")
            XCTAssertTrue(guide(c).text.contains("RIGHT does not fire, or the switch was on OFF."), "\(kind.name): \(guide(c).text)")
        }
    }

    /// Nobody can say more than that when the engine is not heard any more. It may have stopped.
    func testAnEngineThatIsNotHeardOnBothMayHaveStopped() {
        let c = cockpit(seed: 230)
        open(c)
        check(c, .both, 1_800)
        c.engine.wind = 40          // somebody talks, close to the device
        c.run(40) { c.listener.magRestart != nil }
        XCTAssertEqual(c.listener.magRestart, .notHeard)
        XCTAssertTrue(guide(c).text.contains("If it has stopped on the ground, turn the switch to OFF. If it is running"), guide(c).text)
        c.engine.wind = 0.2
        check(c, .both, 1_800)
        XCTAssertTrue(c.listener.magHeld, guide(c).text)
        XCTAssertNil(c.listener.magRestart)
    }

    /// The sound page covers the check, and the check goes on behind it. What the check asks for is at the top of that page then.
    func testTheSoundPageSaysWhatTheCheckAsksFor() {
        let c = cockpit(seed: 240)
        func said() -> String? { MagCheckGuide.onTheSoundPage(c.listener, c.aircraft.powerplant ?? PowerplantSpec())?.text }
        open(c)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        XCTAssertNil(said(), "nothing is tapped yet")
        check(c, .both, 1_800)
        check(c, .left, 1_720)
        XCTAssertEqual(said(), "LEFT read. Turn the switch back to BOTH, then tap BOTH.")
        c.device.inputs.thermal = .serious
        c.run(1)
        let paused = said() ?? ""
        XCTAssertTrue(paused.hasPrefix("If the engine is running, make sure that the switch is on BOTH. If it has stopped on the ground, turn the switch to OFF."), paused)
        XCTAssertTrue(paused.contains("hot"), paused)
        c.device.inputs.thermal = .nominal
        c.run(7)
        check(c, .both, 1_800); check(c, .left, 1_720); check(c, .both, 1_800); check(c, .right, 1_700); check(c, .both, 1_800)
        c.run(8) { c.listener.magSummary != nil }
        XCTAssertEqual(c.listener.magSummary?.isConfirmed, true)
        XCTAssertNil(said(), "BOTH is read last")
        c.listener.resetMagCheck()
        check(c, .both, 1_800); check(c, .left, 1_720)
        c.listener.endMagCheck()
        XCTAssertNil(said(), "the check is closed, and its last readings do not count")
    }

    /// The same when it ends without a last BOTH: nobody knows where the switch is.
    func testTheSoundPageSaysWhereTheSwitchBelongsAfterACheckWithoutALastBoth() {
        let c = cockpit(seed: 241)
        open(c)
        check(c, .both, 1_800); check(c, .left, 1_720); check(c, .both, 1_800); check(c, .right, 1_700)
        c.engine.power = 0.12
        c.engine.rpmTarget = 1_000
        c.run(90) { c.listener.magSummary != nil }
        XCTAssertEqual(c.listener.magSummary?.isConfirmed, false)
        let said = MagCheckGuide.onTheSoundPage(c.listener, c.aircraft.powerplant ?? PowerplantSpec())
        XCTAssertEqual(said?.text, "If the engine is running, make sure that the switch is on BOTH. If it has stopped on the ground, turn the switch to OFF.")
        XCTAssertEqual(said?.isWarning, true)
    }

    /// The engine just keeps running on RIGHT, at a little more than half of BOTH.
    func testAnEngineThatHardlyRunsOnAMagIsNamed() {
        let c = cockpit(seed: 171)
        open(c)
        check(c, .both, 1_800); check(c, .left, 1_720); check(c, .both, 1_800)
        c.listener.selectMag(.right)
        c.engine.rpmTarget = 0.55 * 1_800
        c.run(12) { c.listener.magRestart != nil }
        XCTAssertEqual(c.listener.magRestart, .fellFar)
        XCTAssertTrue(guide(c).text.contains("RPM fell very far on RIGHT. If the engine quit or nearly quit, stop the check: that mag is bad"), guide(c).text)
        check(c, .both, 1_800)
        XCTAssertTrue(guide(c).text.contains("ran badly on RIGHT"), guide(c).text)
    }

    /// The reason for a wait goes away when nothing is heard any more: nobody knows whether it still holds.
    func testAReasonGoesWhenTheEngineIsNotHeard() {
        let c = cockpit(seed: 172)
        open(c)
        check(c, .both, 1_800)
        c.listener.selectMag(.left)     // and the switch is not turned
        c.run(6)
        XCTAssertTrue(guide(c).text.hasPrefix("Little or no drop so far"), guide(c).text)
        c.engine.settling = 1; c.engine.power = 0; c.engine.rpmTarget = 0
        c.run(12)
        XCTAssertTrue(guide(c).text.hasPrefix("LEFT could not be read. If the engine is running, turn the switch back to BOTH"), guide(c).text)
        XCTAssertTrue(guide(c).needsAttention)
    }

    /// The throttle goes up while RIGHT is selected, and RIGHT stays live. 2/3 or 3/4 of the new RPM is where a mag
    /// can be, and half of the simulated airplanes were read there: a drop, and a live mag that passes.
    func testAddedPowerIsNotADrop() {
        for (i, kind) in SimEngine.fleet.enumerated() {
            let c = cockpit(kind, seed: UInt64(100 + i), tailpipes: 1 + i % 2), both = 0.6 * Double(kind.spec.rpmMax)
            let more = i % 2 == 0 ? 1.12 : 1.25
            open(c)
            c.engine.rpmTarget = both
            c.run(3)
            check(c, .both, both)
            check(c, .left, both - 80)
            check(c, .both, both)
            c.listener.selectMag(.right)
            c.run(0.8)
            c.engine.rpmTarget = more * both
            c.run(14) { c.listener.magSummary != nil || c.listener.magRestart != nil }
            XCTAssertNil(c.listener.magSummary, "\(kind.name), \(more) times the RPM")
            XCTAssertEqual(c.listener.magRestart, .rpmChanged, "\(kind.name), \(more) times the RPM")
        }
    }

    /// On this airplane 1.5 times a mag's RPM fits a little better than the RPM itself. That must not pass for a
    /// moved throttle, or the check asks for BOTH again and again.
    func testAMultipleOfAMagIsNotTheThrottle() {
        let c = cockpit(SimEngine.fleet[3], seed: 2_510, tailpipes: 2)
        runUp(c, left: 129, right: 140)
        XCTAssertNil(c.listener.magRestart)
        assertDrops(c, 129, 140, c.engine.kind.name)
    }

    /// Two airplanes on which 1.5 or 2 times the RPM fits the sound a little better. The guard against that
    /// (`RPMTracker`, step 2) decides here.
    func testBothIsRightWhereAMultipleFitsBetter() {
        for (kind, seed, rpm) in [(3, UInt64(53_200_017), 1_705.0), (4, 54_200_075, 2_129)] {
            let c = cockpit(SimEngine.fleet[kind], seed: seed, tailpipes: 2)
            open(c)
            check(c, .both, rpm)
            XCTAssertEqual(Double(c.listener.magRPM[0] ?? 0), rpm, accuracy: 25, c.engine.kind.name)
        }
    }

    func testTheMagsInEitherOrder() {
        let c = cockpit(seed: 60)
        runUp(c, left: 60, right: 95, rightFirst: true)
        assertDrops(c, 60, 95, "RIGHT first")
    }

    /// The newest reading of a mag counts.
    func testAMagCanBeReadAgain() {
        let c = cockpit(seed: 61), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        check(c, .left, both - 160)
        check(c, .both, both)
        check(c, .left, both - 60)
        check(c, .both, both)
        check(c, .right, both - 95)
        lastBoth(c, both)
        assertDrops(c, 60, 95, "LEFT read twice")
    }

    // MARK: - The mag check: how it starts and ends

    /// Each sentence on the screen, and the button it is about, in the order a pilot meets them.
    func testTheScreenSaysWhatToDoNext() {
        let c = cockpit(seed: 62), both = runUpRPM(c)
        func assertSays(_ words: String, next: Set<Position>, file: StaticString = #filePath, line: UInt = #line) {
            let g = guide(c)
            XCTAssertTrue(g.text.contains(words), g.text, file: file, line: line)
            XCTAssertEqual(Set(Position.allCases.filter(g.isNext)), next, g.text, file: file, line: line)
            for p in next { XCTAssertTrue(c.listener.canSelectMag(p), "\(p) can be tapped", file: file, line: line) }
        }
        open(c)
        assertSays("tap BOTH", next: [.both])
        c.listener.selectMag(.both)
        assertSays("Listening for the engine", next: [])
        c.run(3)
        assertSays("Reading BOTH", next: [])
        check(c, .both, both)
        assertSays("Turn the switch to LEFT and tap LEFT, or to RIGHT and tap RIGHT", next: [.left, .right])
        XCTAssertNotNil(guide(c).tachNote)
        check(c, .left, both - 75)
        assertSays("LEFT read. Turn the switch back to BOTH", next: [.both])
        check(c, .both, both)
        assertSays("Turn the switch to RIGHT, then tap RIGHT", next: [.right])
        XCTAssertNil(guide(c).tachNote, "once is enough")
        check(c, .right, both - 100)
        assertSays("RIGHT read. Turn the switch back to BOTH, then tap BOTH", next: [.both])
        lastBoth(c, both)
    }

    /// Half a minute of random taps, switch and throttle moves and lost sound. Then a pilot takes over who knows
    /// only what the screen says. It has to lead to a result, and the right one, from wherever the check was left.
    func testTheScreenLeadsToTheRightResultFromAnywhere() {
        for seed in UInt64(1)...8 {
            var r = SimRandom(seed)
            let kind = SimEngine.fleet[Int(seed) % SimEngine.fleet.count]
            let c = cockpit(kind, seed: 500 + seed, tailpipes: 1 + Int(seed % 2)), l = c.listener
            let drops = [0, seed % 3 == 0 ? 0 : 45 + 100 * r.uniform(), seed % 5 == 0 ? 0 : 45 + 100 * r.uniform()]
            let pilot = ScreenPilot(c, throttle: runUpRPM(c), drops: drops)
            open(c)
            for _ in 0..<12 where l.magSummary == nil {
                let p = Position(rawValue: Int(3 * r.uniform())) ?? .both
                switch r.uniform() {
                case ..<0.4: l.selectMag(p)
                case ..<0.75: pilot.turn(p)
                case ..<0.9: c.engine.rpmTarget *= 0.8 + 0.4 * r.uniform()
                default: l.setForeground(false); c.run(2); l.setForeground(true)
                }
                c.run(0.2 + 4 * r.uniform())
            }
            if l.magSummary != nil { l.resetMagCheck() }
            pilot.turn(pilot.position)
            c.run(3)
            for _ in 0..<150 where l.magSummary == nil { pilot.doWhatTheScreenSays() }
            guard let s = l.magSummary else { XCTFail("\(kind.name), \(seed): \(guide(c).text)"); continue }
            for (mag, reading) in [(Position.left, s.left), (.right, s.right)] where pilot.hasTapped.contains(mag) {
                XCTAssertEqual(reading.drop, drops[mag.rawValue], accuracy: 25, "\(kind.name), \(seed): \(mag)")
                XCTAssertEqual(s.findings.contains(.noDrop(mag)), drops[mag.rawValue] == 0, "\(kind.name), \(seed): \(mag)")
            }
        }
    }

    /// The throttle sinks just before RIGHT is tapped, and RIGHT stays live. That is a healthy drop of 90 to the
    /// ear, and the check used to end there, in green. The BOTH after it shows what it was.
    func testAThrottleThatMovedBeforeTheLastMagIsCaught() {
        for seed in UInt64(63)...66 {
            let c = cockpit(seed: seed), both = runUpRPM(c), lower = both - 90
            open(c)
            check(c, .both, both)
            check(c, .left, both - 75)
            check(c, .both, both)
            c.engine.rpmTarget = lower
            c.run(1)
            check(c, .right, lower)
            XCTAssertEqual(Double(c.listener.magRPM[2] ?? 0), lower, accuracy: 25)
            check(c, .both, lower)
            XCTAssertNil(c.listener.magSummary)
            XCTAssertEqual(c.listener.magWait, .notBack)
            c.listener.selectMag(.both)
            c.run(10) { c.listener.magHeld }
            XCTAssertNil(c.listener.magRPM[2], "RIGHT has to be read again: \(guide(c).text)")
            check(c, .right, lower)
            lastBoth(c, lower)
            assertDrops(c, 75, 0, "airplane \(seed)")
            XCTAssertEqual(c.listener.magSummary?.findings.contains(.noDrop(.right)), true)
        }
    }

    /// The same, and then the pilot does not do what the screen asks for, but closes the throttle.
    func testAThrottleThatMovedIsReportedWhenThePilotStopsThere() {
        let c = cockpit(seed: 67), both = runUpRPM(c), lower = both - 90
        open(c)
        check(c, .both, both)
        check(c, .left, both - 75)
        check(c, .both, both)
        c.engine.rpmTarget = lower
        c.run(1)
        check(c, .right, lower)
        c.listener.selectMag(.both)
        c.run(8)
        c.engine.rpmTarget = 0.37 * Double(c.engine.kind.spec.rpmMax)
        c.engine.power = 0.12
        c.run(15) { c.listener.magSummary != nil }
        guard case .differs(let rpm)? = c.listener.magSummary?.closing else {
            return XCTFail("got \(String(describing: c.listener.magSummary?.closing)), \(guide(c).text)")
        }
        XCTAssertEqual(rpm, lower, accuracy: 25)
        XCTAssertEqual(c.listener.magSummary?.isClean, false)
        c.run(1)
        XCTAssertFalse(c.mic.isRunning)
    }

    /// The pilot turns the switch back to BOTH after the second mag and forgets to tap.
    func testTheLastBothNeedsNoTap() {
        for seed in UInt64(68)...71 {
            let c = cockpit(seed: seed), both = runUpRPM(c)
            open(c)
            check(c, .both, both)
            check(c, .left, both - 75)
            check(c, .both, both)
            check(c, .right, both - 95)
            c.run(2)
            c.engine.rpmTarget = both
            c.run(10) { c.listener.magSummary != nil }
            assertDrops(c, 75, 95, "airplane \(seed)")
            XCTAssertEqual(c.listener.magSummary?.closing, .back, "airplane \(seed)")
        }
    }

    /// The pilot closes the throttle as soon as the last check mark shows, as an earlier version asked for. The
    /// drops stay, and the screen says that no BOTH confirmed them. The last windows hold the closing, and it
    /// smears the tones: a healthy mag looked rough in 2 of 3 simulated checks.
    func testClosingTheThrottleAtTheLastCheckMarkKeepsTheDrops() {
        for seed in UInt64(63)...66 {
            let c = cockpit(seed: seed), both = runUpRPM(c)
            open(c)
            check(c, .both, both)
            check(c, .left, both - 75)
            check(c, .both, both)
            check(c, .right, both - 95)
            XCTAssertNil(c.listener.magSummary)
            c.engine.rpmTarget = 1_000
            c.engine.power = 0.12
            c.run(15) { c.listener.magSummary != nil }
            assertDrops(c, 75, 95, "airplane \(seed)")
            XCTAssertEqual(c.listener.magSummary?.findings, [], "airplane \(seed)")
            XCTAssertEqual(c.listener.magSummary?.closing, .notHeard, "airplane \(seed)")
        }
    }

    /// The result stays, and the microphone is off, until the pilot starts over.
    func testAnIdleIsNotTakenForBoth() {
        // Half of run-up RPM. On these airplanes twice that was read, and the check was over with everything in order.
        for (kind, seed, tailpipes, both, idle, isLive, taps) in [(0, UInt64(700_000), 1, 1_738.0, 873.0, false, true), (3, 700_024, 2, 1_853, 913, false, false),
                                                                  (4, 700_032, 1, 2_103, 1_058, false, false), (0, 700_049, 2, 1_681, 842, true, false)] {
            let c = cockpit(SimEngine.fleet[kind], seed: seed, tailpipes: tailpipes), what = "\(c.engine.kind.name), airplane \(seed)"
            open(c)
            check(c, .both, both)
            check(c, .left, both - 90)
            check(c, .both, both)
            check(c, .right, both - 80)         // when it is live, this is the throttle
            if taps { c.listener.selectMag(.both); c.run(0.3) } else { c.run(1) }
            c.engine.rpmTarget = idle
            c.engine.power = 0.12
            c.run(90) { c.listener.magSummary != nil }
            XCTAssertEqual(c.listener.magSummary?.closing, .notHeard, "\(what), \(isLive ? "live" : "healthy")")
        }
    }

    func testTheResultStaysUntilStartOver() {
        let c = cockpit(seed: 81)
        runUp(c, left: 60, right: 95)
        let result = c.listener.magSummary
        XCTAssertNotNil(result)
        XCTAssertFalse(c.mic.isRunning, "nothing is left to hear")
        for p in Position.allCases {
            XCTAssertFalse(c.listener.canSelectMag(p))
            c.listener.selectMag(p)
        }
        c.run(15)
        XCTAssertEqual(c.listener.magSummary, result)
        XCTAssertEqual(c.mic.starts, 1)
        c.engineListenerAirborne = true
        c.run(60)
        XCTAssertEqual(c.mic.starts, 1, "nor in flight, when nobody tapped Done")
        c.engineListenerAirborne = false
        c.listener.resetMagCheck()
        assertEmpty(c, "Start over")
        XCTAssertTrue(c.mic.isRunning, "and listens again")
    }

    /// A phone call comes when both mags are read. Their drops are kept.
    func testAnInterruptionAfterTheLastMagKeepsTheResult() {
        let c = cockpit(seed: 82), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        check(c, .left, both - 60)
        check(c, .both, both)
        check(c, .right, both - 95)
        XCTAssertNil(c.listener.magSummary)
        c.listener.setForeground(false)
        assertDrops(c, 60, 95, "at once")
        XCTAssertEqual(c.listener.magSummary?.closing, .notHeard)
        c.listener.setForeground(true)
        c.run(5)
        XCTAssertNil(c.listener.magRestart)
        XCTAssertNotNil(c.listener.magSummary)
        XCTAssertFalse(c.mic.isRunning)
    }

    /// A finished check is not another airplane's.
    func testTheSheetStartsEmpty() {
        let c = cockpit(seed: 44)
        runUp(c, left: 75, right: 100)
        XCTAssertNotNil(c.listener.magSummary)
        c.listener.endMagCheck()
        var other = AircraftProfile()
        other.powerplant = c.aircraft.powerplant
        XCTAssertTrue(c.listener.beginMagCheck(other))
        assertEmpty(c, "another airplane")
    }

    /// "See the sound" opens over the sheet: BOTH stays read, and the check goes on after it.
    func testSeeTheSoundKeepsTheMagCheck() {
        let c = cockpit(seed: 45), both = runUpRPM(c)
        open(c)
        XCTAssertEqual(c.mic.asked, 1, "the sheet asks for the microphone")
        check(c, .both, both)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        XCTAssertEqual(c.mic.asked, 2, "and so does the sound screen, which also opens by itself")
        c.run(5)
        c.listener.endWatching()
        c.run(1)
        XCTAssertEqual(c.listener.magPosition, .both)
        XCTAssertNotNil(c.listener.magRPM[0], "BOTH is still read")
        check(c, .left, both - 75)
        check(c, .both, both)
        check(c, .right, both - 100)
        lastBoth(c, both)
        assertDrops(c, 75, 100, "after See the sound")
        XCTAssertEqual(c.mic.starts, 1, "the microphone never closed in between")
    }

    /// Once the result shows, nothing works it out again.
    func testTheResultIsComputedOnce() {
        let c = cockpit(seed: 46)
        var published = 0
        let watch = c.listener.$magSummary.sink { if $0 != nil { published += 1 } }
        runUp(c, left: 75, right: 100)
        c.run(10)
        XCTAssertEqual(published, 1)
        watch.cancel()
    }

    /// A reading must come from after the tap, and a window of sound must have no gap in it.
    func testATapOrAGapDropsTheSoundBeforeIt() {
        let c = cockpit()
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(5)
        for (what, happens) in [("a tap", { c.listener.selectMag(.both) }), ("the microphone stopping by itself", { c.mic.die() })] {
            XCTAssertNotNil(c.listener.latest, what)
            happens()
            c.run(1.8)
            XCTAssertTrue(c.mic.isRunning, what)
            XCTAssertNil(c.listener.latest, "\(what): a window is 2 s of sound, all of it new")
            XCTAssertEqual(c.listener.display.rowsFilled, 0, "\(what): and nothing old is shown as if it were now")
            c.run(3)
            XCTAssertNotNil(c.listener.latest, what)
        }
    }

    /// A phone call in the middle of the check. The throttle is set a little lower afterwards, so a mag that
    /// stays live would show a drop against the old BOTH.
    func testAnInterruptionStartsTheCheckOver() {
        let c = cockpit(seed: 83), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        c.listener.selectMag(.left)
        c.run(1)
        XCTAssertNotNil(c.listener.magRPM[0])
        c.listener.setForeground(false)
        c.engine.rpmTarget = both - 80
        c.run(30)
        c.listener.setForeground(true)
        c.run(20)
        XCTAssertEqual(c.listener.magRestart, .interrupted)
        XCTAssertTrue(guide(c).text.contains("interrupted"), "the screen says so")
        assertEmpty(c, "after the call")

        c.listener.endMagCheck()
        runUp(c, left: 60, right: 95)
        XCTAssertNil(c.listener.magRestart)
        assertDrops(c, 60, 95, "the second try")
        let result = c.listener.magSummary
        c.listener.setForeground(false)
        c.run(10)
        c.listener.setForeground(true)
        c.run(5)
        XCTAssertEqual(c.listener.magSummary, result, "a result that is there stays there")
        XCTAssertNil(c.listener.magRestart)
    }

    /// The iPad was too busy to run the app for some seconds. Sound was lost, and with it what the engine did.
    func testLostSoundStartsTheCheckOver() {
        let c = cockpit(seed: 89), both = runUpRPM(c)
        open(c)
        check(c, .both, both)
        c.isStuck = true
        c.run(1)
        c.isStuck = false
        c.run(1)
        XCTAssertTrue(c.listener.magHeld, "a second of sound fits in the buffer")
        c.isStuck = true
        c.run(5)
        c.isStuck = false
        c.run(1)
        XCTAssertTrue(c.mic.isRunning)
        XCTAssertEqual(c.listener.magRestart, .interrupted)
        assertEmpty(c, "after 5 s without the app")
    }

    // MARK: - Listening for a long time

    /// The old limit of 20 microphone starts counted every duty cycle, so listening ended after 10 minutes.
    func testInFlightListeningOutlastsTheRestartLimit() {
        let c = cockpit(rpm: 2_400, inFlightAllowed: true)
        c.engineListenerAirborne = true
        c.listener.inFlightEnabled = true
        c.run(12 * 60)
        XCTAssertGreaterThan(c.mic.starts, EngineListener.maxMicStarts, "the test must pass the old limit")
        let heard = c.listener.displayRevision
        c.run(2 * 60)
        XCTAssertGreaterThan(c.listener.displayRevision, heard + 5, "still listening after 12 minutes")
    }

    func testAMicrophoneThatFailsIsRetriedGentlyAndRecovers() {
        let c = cockpit()
        c.mic.refusal = "The microphone could not start."
        c.listener.beginWatching(c.aircraft)
        c.run(10 * 60)
        XCTAssertLessThanOrEqual(c.mic.starts, EngineListener.maxMicStarts + 10, "after 20 tries, one a minute")
        guard case .unavailable(let why) = c.listener.status else { return XCTFail("got \(c.listener.status)") }
        XCTAssertTrue(why.contains("could not start"), why)
        c.mic.refusal = nil
        c.run(70)
        XCTAssertEqual(c.listener.status, .listening)
        // Stopping every few seconds is no reason to give up while there is enough sound in between.
        c.mic.diesAfter = 5
        let before = c.mic.starts
        c.run(150) { c.listener.status != .listening }
        XCTAssertEqual(c.listener.status, .listening)
        XCTAssertGreaterThan(c.mic.starts, before + EngineListener.maxMicStarts)
    }

    /// After 20 failed starts it tries once a minute. A pilot who ended the phone call, or gave access late, does
    /// not have to wait for that.
    func testThePilotDoesNotWaitForTheSlowRetry() {
        let c = cockpit()
        func failUntilSlow(_ why: String) {
            c.mic.refusal = why
            c.mic.die()
            c.run(5 * 60) { if case .unavailable(let s) = c.listener.status { return s.contains("once a minute") } else { return false } }
            XCTAssertNotEqual(c.listener.status, .listening)
            c.mic.refusal = nil
            c.run(5)
            XCTAssertNotEqual(c.listener.status, .listening, "the next try is a minute away")
        }
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        failUntilSlow("The audio session could not start.")
        c.listener.resetMagCheck()
        XCTAssertEqual(c.listener.status, .listening, "Start over tries at once")
        failUntilSlow("Microphone access is off.")
        c.listener.retryMicrophone()
        XCTAssertEqual(c.listener.status, .listening, "and so does the answer to the permission question")
    }

    /// Two seconds of sound at a time are a window, but never a reading. The mag check waited for one for ever,
    /// and the screen did not say why.
    func testAMicrophoneThatStopsTooSoonIsReported() {
        let c = cockpit()
        c.mic.diesAfter = 2.7
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(100) { c.listener.status != .listening }
        guard case .unavailable(let why) = c.listener.status else { return XCTFail("got \(c.listener.status)") }
        XCTAssertTrue(why.contains("keeps stopping"), why)
        XCTAssertGreaterThan(c.listener.displayRevision, EngineListener.maxMicStarts / 2, "although it brings sound")
    }

    /// It says it is running, but nothing arrives. The screen said "Listening for the engine…" for ever.
    func testAMicrophoneThatBringsNothingIsRestartedAndTheScreenSaysSo() {
        let c = cockpit()
        c.mic.isDead = true
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(6) { c.listener.status != .listening }
        guard case .unavailable(let why) = c.listener.status else { return XCTFail("got \(c.listener.status)") }
        XCTAssertTrue(why.contains("No sound"), why)
        XCTAssertFalse(c.mic.isRunning)
        c.run(10 * 60)
        XCTAssertGreaterThan(c.mic.starts, 5, "it keeps trying")
        XCTAssertLessThanOrEqual(c.mic.starts, EngineListener.maxMicStarts + 10, "but no more often than one that fails")
        c.mic.isDead = false
        c.run(70)
        XCTAssertEqual(c.listener.status, .listening)
        XCTAssertNotNil(c.listener.latest)
    }

    /// The whole app shares one audio session. Releasing it while live transcription runs would stop the
    /// transcription, and holding on to it after the screen is closed would keep other apps' sound down.
    func testTheAudioSessionIsLeftToTranscriptionAndReleasedAtTheEnd() {
        let c = cockpit()
        c.listener.beginWatching(c.aircraft)
        c.run(3)
        c.engineListenerMicBusy = true
        c.run(6)
        XCTAssertFalse(c.mic.isRunning)
        XCTAssertTrue(c.mic.sessionIsActive, "transcription is using it")
        c.mic.sessionIsActive = false
        c.engineListenerMicBusy = false
        c.run(8)
        XCTAssertTrue(c.mic.isRunning)
        c.mic.die()
        c.listener.endWatching()
        XCTAssertFalse(c.mic.sessionIsActive, "also after a microphone that stopped by itself")
    }

    func testTheMicrophoneClosesInTheBackgroundAndWithTheScreen() {
        let c = cockpit()
        c.listener.beginWatching(c.aircraft)
        c.run(5)
        XCTAssertTrue(c.mic.isRunning)
        c.listener.setForeground(false)
        XCTAssertFalse(c.mic.isRunning)
        c.run(60)
        XCTAssertEqual(c.mic.starts, 1)
        c.listener.setForeground(true)
        c.run(5)
        XCTAssertTrue(c.mic.isRunning)
        c.listener.endWatching()
        XCTAssertFalse(c.mic.isRunning)
        XCTAssertEqual(c.listener.tickInterval, 0, "no timer runs when nothing listens")
    }

    /// The screen searches the whole RPM range in every window. When it looked only near the last RPM, idle
    /// to takeoff power left it on half or double the RPM on every simulated airplane.
    func testTheSoundScreenFollowsTheThrottle() {
        let c = cockpit(seed: 91, rpm: 1_000)
        c.engine.power = 0.12
        c.listener.beginWatching(c.aircraft)
        for (rpm, power) in [(1_000.0, 0.12), (2_350, 0.7), (1_700, 0.35), (2_350, 0.7)] {
            c.engine.rpmTarget = rpm
            c.engine.power = power
            c.run(8)
            XCTAssertEqual(c.listener.latest?.rpm ?? 0, rpm, accuracy: 30)
        }
    }

    /// Slow idle on three common trainers, where twice the RPM fits a little better. The guard against that
    /// (`RPMTracker`, step 2) decides here.
    func testTheSoundScreenReadsASlowIdle() {
        for seed in [UInt64(13), 18, 23] {
            let c = cockpit(seed: seed, rpm: 600)
            c.engine.power = 0.12
            c.listener.beginWatching(c.aircraft)
            c.run(5)
            XCTAssertEqual(c.listener.latest?.rpm ?? 0, 600, accuracy: 30, "airplane \(seed)")
        }
    }

    // MARK: - In flight, this build only listens when asked

    /// An older build, or one with in-flight listening, learned this airplane's normal and saved it.
    func testASavedNormalIsNeitherUsedNorChanged() {
        let c = cockpit(rpm: 2_400)
        c.engine.power = 0.7
        var normal = PowerplantBaseline()
        for i in 0..<60 {
            normal.learn(EngineWindowResult(rpm: 2_400, confidence: 3, horDB: -30 + Double(i % 3), floorDB: -40, clipped: false))
        }
        XCTAssertTrue(c.store.save(normal, aircraft: c.aircraft.id, spec: c.engine.kind.spec))
        c.engineListenerAirborne = true
        c.listener.beginWatching(c.aircraft)
        c.run(30) { judged(c) }
        XCTAssertFalse(judged(c), "\(String(describing: c.listener.assessment))")
        XCTAssertEqual(c.listener.baselineWindows, 0)
        c.listener.shutdown()
        XCTAssertEqual(c.store.load(aircraft: c.aircraft.id, spec: c.engine.kind.spec), normal)
    }

    func testNothingIsJudgedLearnedOrSavedInFlight() {
        XCTAssertFalse(Features.engineInFlightListening, "needs real recordings first: see Features")
        let c = cockpit(rpm: 2_400)
        c.engine.power = 0.7
        c.engineListenerAirborne = true
        c.listener.inFlightEnabled = true          // left on by an older build
        c.run(2 * 60)
        XCTAssertEqual(c.mic.starts, 0, "the microphone stays off until a screen is opened")
        c.listener.beginWatching(c.aircraft)
        c.run(30)
        c.engine.deadCylinder = 1
        c.run(30) { judged(c) || c.listener.alert != nil }
        XCTAssertGreaterThan(c.listener.displayRevision, 90, "it does listen")
        XCTAssertFalse(judged(c), "\(String(describing: c.listener.assessment))")
        XCTAssertNil(c.listener.alert)
        XCTAssertEqual(c.listener.baselineWindows, 0)
        c.listener.shutdown()
        XCTAssertEqual(savedFiles(c), 0)
    }
}

/// A pilot who reads the sentence on the screen and does what it says, whatever the listener is up to. The engine never quits
/// here, so what the screen says about that is left aside.
@MainActor
private final class ScreenPilot {
    typealias Position = MagCheckAssist.Position
    private let c: SimCockpit
    private let throttle: Double, drops: [Double]
    private(set) var position = Position.both
    /// Mags tapped against a BOTH of this pilot's own.
    private(set) var hasTapped: Set<Position> = []
    private var hasTappedBoth = false

    init(_ c: SimCockpit, throttle: Double, drops: [Double]) {
        self.c = c
        self.throttle = throttle
        self.drops = drops
    }

    func turn(_ p: Position) {
        position = p
        c.engine.rpmTarget = throttle - drops[p.rawValue]
    }

    private func tap(_ p: Position) {
        XCTAssertTrue(c.listener.canSelectMag(p), "the screen asks for a button that is off")
        c.listener.selectMag(p)
        if p == .both { hasTappedBoth = true } else if hasTappedBoth { hasTapped.insert(p) }
    }

    func doWhatTheScreenSays() {
        let text = MagCheckGuide(c.listener, c.aircraft.powerplant ?? PowerplantSpec()).text
        func names(_ words: (String) -> String) -> Position? {
            [Position.left, .right].first { text.contains(words(MagCheckGuide.name($0))) }
        }
        if text.hasSuffix("then tap BOTH.") {
            turn(.both)
            c.run(1)
            tap(.both)
        } else if text.hasSuffix("the throttle moved: tighten its friction lock, then tap BOTH again.") {
            if position == .both { tap(.both) } else { turn(.both) }
        } else if text.hasPrefix("RPM dropped. If you turned the switch") {
            if position == .both { turn(.both) } else { tap(position) }
        } else if c.listener.magMayHaveQuit, let p = names({ "urn the switch to \($0)" }) {
            turn(p)         // no engine quits here, so the pilot goes on
            c.run(0.6)
            tap(p)
        } else if let p = names({ "Make sure that the switch is on \($0), then tap" }) ?? names({ "urn the switch to \($0), tap" }) {
            turn(p)
            c.run(1)
            tap(p)
        } else if let p = names({ "If the switch is on \($0), wait" }), p != position {
            turn(p)
            tap(p)
        } else if text.hasPrefix("BOTH read") || text.hasPrefix("RPM on BOTH was not the same"), let p = names({ "urn the switch to \($0)" }) {
            turn(p)
            c.run(0.6)
            tap(p)
        } else if text.contains("too low for a run-up") {
            turn(position)
        }
        c.run(1)
    }
}
