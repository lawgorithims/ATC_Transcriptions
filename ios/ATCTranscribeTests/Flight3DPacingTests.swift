import XCTest
@testable import ATCTranscribe

/// The frame pacer, the thermal governor, the watchdog and the pixel budget, each walked with a fake clock.
///
/// These four decide things nobody can see by looking at one frame: whether the view is drawing thirty
/// times a second while nothing moves (a battery bug), whether it has stopped drawing while something does
/// (a stale picture that looks live, the worst failure this view has), whether a hot device ever gets
/// closed, and how many pixels a large tablet is asked to fill. None of them reads a clock, so every case
/// here is a list of times and the answers that must come back.
final class Flight3DPacingTests: XCTestCase {

    // MARK: Fixtures

    private func stats(speed: Double, animating: Bool) -> Flight3DFrameStats {
        Flight3DFrameStats(maxScreenSpeedPtPerS: speed, isAnimating: animating, droppedLineSegments: 0)
    }

    /// Runs a display link for `seconds` at `hz`, presenting a frame with `stats` whenever the pacer says
    /// draw, and returns how many frames were drawn. `jitterS` moves every other tick early and the rest late.
    private func drawCount(_ pacer: inout Flight3DPacer, from startS: TimeInterval = 0, seconds: Double, hz: Double = 30,
                           jitterS: Double = 0, presenting stats: Flight3DFrameStats) -> Int {
        var draws = 0
        for k in 0 ..< Int((seconds * hz).rounded()) {
            let now = startS + Double(k) / hz + (k % 2 == 0 ? -jitterS : jitterS)
            switch pacer.tick(nowS: now, nextTimedChangeS: nil) {
            case .draw:
                draws += 1
                pacer.noteFrame(stats, nowS: now)
            case .skip:
                break
            case .sleep:
                return draws
            }
        }
        return draws
    }

    // MARK: Pacer

    func testNoDrawWithoutReason() {
        var pacer = Flight3DPacer()
        XCTAssertEqual(pacer.targetFps, 0, "a new pacer wants nothing")
        for k in 0 ..< 90 {
            XCTAssertEqual(pacer.tick(nowS: Double(k) / 30, nextTimedChangeS: nil), .sleep(wakeAtS: nil),
                           "nothing changed: no frame, and the link may pause")
        }
        pacer.setSlow(true)
        pacer.noteTouch(active: false)
        XCTAssertEqual(pacer.tick(nowS: 4, nextTimedChangeS: nil), .sleep(wakeAtS: nil), "neither of these is a reason to draw")
        XCTAssertEqual(pacer.targetFps, 0)
    }

    func testOneDrawPerDirty() {
        var pacer = Flight3DPacer()
        pacer.noteDirty()
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 100, nextTimedChangeS: nil), .draw, "a change is drawn on the next tick")
        pacer.noteFrame(.idle, nowS: 100)
        XCTAssertEqual(pacer.tick(nowS: 100 + 1.0 / 30, nextTimedChangeS: nil), .sleep(wakeAtS: nil), "once, however often it was noted")
        XCTAssertEqual(pacer.tick(nowS: 100 + 2.0 / 30, nextTimedChangeS: nil), .sleep(wakeAtS: nil))

        // A change right after a frame waits for the next tick of a 30 Hz link, and no longer.
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 100.001, nextTimedChangeS: nil), .skip, "one frame interval has not passed")
        XCTAssertEqual(pacer.targetFps, 0, "a frame that is owed does not raise the rate")
        XCTAssertEqual(pacer.tick(nowS: 100 + 1.0 / 30, nextTimedChangeS: nil), .draw)
        pacer.noteFrame(.idle, nowS: 100 + 1.0 / 30)
        XCTAssertEqual(pacer.tick(nowS: 100 + 2.0 / 30, nextTimedChangeS: nil), .sleep(wakeAtS: nil))

        // A clock that steps back (the app's is wall time) must not hold the frame until it catches up.
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 40, nextTimedChangeS: nil), .draw)
    }

    func testThirtyFifteenTenFromSpeed() {
        let cases: [(speed: Double, animating: Bool, fps: Int)] = [
            (400, true, 30), (Flight3DLimits.speedFastPtPerS, true, 30), (Flight3DLimits.speedFastPtPerS, false, 30),
            (39.9, true, 15), (Flight3DLimits.speedSteadyPtPerS, true, 15), (12, false, 15),
            (7.9, true, 10), (0.01, false, 10), (0, true, 10),
            (0, false, 0),
        ]
        for c in cases {
            var pacer = Flight3DPacer()
            pacer.noteDirty()
            let frame = stats(speed: c.speed, animating: c.animating)
            let drawn = drawCount(&pacer, seconds: 3, presenting: frame)
            XCTAssertEqual(pacer.targetFps, c.fps, "speed \(c.speed) pt/s, animating \(c.animating)")
            // The first frame is the dirty one; after it the rate is the target's.
            XCTAssertEqual(drawn, c.fps == 0 ? 1 : 3 * c.fps, "frames in three seconds at speed \(c.speed), animating \(c.animating)")
        }
        XCTAssertEqual([Flight3DLimits.fpsFast, Flight3DLimits.fpsSteady, Flight3DLimits.fpsSlow], [30, 15, 10])
        XCTAssertEqual([Flight3DLimits.speedFastPtPerS, Flight3DLimits.speedSteadyPtPerS], [40, 8])

        // A real display link ticks a little early as often as late. That must not halve the rate...
        for (speed, fps) in [(400.0, 30), (20.0, 15), (1.0, 10)] {
            var jittery = Flight3DPacer()
            jittery.noteDirty()
            let drawn = drawCount(&jittery, seconds: 3, jitterS: 0.0015, presenting: stats(speed: speed, animating: true))
            XCTAssertEqual(drawn, 3 * fps, "\(fps) frames a second survive 1.5 ms of tick jitter each way")
        }
        // ...and a link that runs faster than asked must not raise it.
        var fastLink = Flight3DPacer()
        fastLink.noteDirty()
        XCTAssertEqual(drawCount(&fastLink, seconds: 3, hz: 60, presenting: stats(speed: 400, animating: true)), 90,
                       "30 frames a second is the cap, whatever the link does")
        var proMotion = Flight3DPacer()
        proMotion.noteDirty()
        XCTAssertEqual(drawCount(&proMotion, seconds: 3, hz: 120, presenting: stats(speed: 400, animating: true)), 90)

        // Touch is 30 whatever the last frame showed, and only while it lasts.
        var touched = Flight3DPacer()
        touched.noteTouch(active: true)
        XCTAssertEqual(touched.targetFps, 30)
        XCTAssertEqual(drawCount(&touched, seconds: 2, presenting: .idle), 60, "a finger on the glass is drawn at 30 even when nothing moved")
        touched.noteTouch(active: false)
        XCTAssertEqual(touched.targetFps, 0)
    }

    func testNoSettleRunOn() {
        var pacer = Flight3DPacer()
        pacer.noteDirty()
        XCTAssertEqual(drawCount(&pacer, seconds: 1, presenting: stats(speed: 90, animating: true)), 30)
        // The next frame shows that the motion has ended.
        XCTAssertEqual(pacer.tick(nowS: 1, nextTimedChangeS: nil), .draw)
        pacer.noteFrame(.idle, nowS: 1)
        XCTAssertEqual(pacer.targetFps, 0)
        XCTAssertEqual(pacer.tick(nowS: 1 + 1.0 / 30, nextTimedChangeS: nil), .sleep(wakeAtS: nil),
                       "a frame that moved nothing and expects nothing is the last: no settle frames after it")
        XCTAssertEqual(drawCount(&pacer, from: 2, seconds: 5, presenting: stats(speed: 90, animating: true)), 0, "and none later")
    }

    func testSleepCarriesNextTimedChange() {
        var pacer = Flight3DPacer()
        XCTAssertEqual(pacer.tick(nowS: 5, nextTimedChangeS: 12.5), .sleep(wakeAtS: 12.5), "the one wake timer is set from this")
        XCTAssertEqual(pacer.tick(nowS: 5, nextTimedChangeS: nil), .sleep(wakeAtS: nil), "nothing timed: wake on input only")
        XCTAssertNotEqual(Flight3DPaceDecision.sleep(wakeAtS: 12.5), .sleep(wakeAtS: 13))
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 5, nextTimedChangeS: 12.5), .draw, "a frame that is owed comes before any sleep")
        pacer.noteFrame(stats(speed: 0, animating: true), nowS: 5)
        XCTAssertEqual(pacer.tick(nowS: 5.01, nextTimedChangeS: 12.5), .skip, "while animating the link keeps running between frames")
        pacer.noteFrame(.idle, nowS: 5.1)
        XCTAssertEqual(pacer.tick(nowS: 5.2, nextTimedChangeS: 20), .sleep(wakeAtS: 20))
    }

    func testSlowCapsAtTenEvenWhileTouching() {
        var pacer = Flight3DPacer()
        pacer.setSlow(true)
        pacer.noteTouch(active: true)
        XCTAssertEqual(pacer.targetFps, 10, "a hot device draws at 10 even under a finger")
        XCTAssertEqual(drawCount(&pacer, seconds: 3, presenting: stats(speed: 500, animating: true)), 30)
        pacer.noteTouch(active: false)
        XCTAssertEqual(pacer.targetFps, 10, "fast motion is 10 too")
        XCTAssertEqual(drawCount(&pacer, from: 3, seconds: 3, presenting: stats(speed: 500, animating: true)), 30)

        // A frame owed while idle is paced at 10 as well, not at the idle 30.
        pacer.noteFrame(.idle, nowS: 6)
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 6 + 1.0 / 30, nextTimedChangeS: nil), .skip)
        XCTAssertEqual(pacer.tick(nowS: 6 + 2.0 / 30, nextTimedChangeS: nil), .skip)
        XCTAssertEqual(pacer.tick(nowS: 6.1, nextTimedChangeS: nil), .draw)

        pacer.noteTouch(active: true)
        pacer.setSlow(false)
        XCTAssertEqual(pacer.targetFps, 30, "cooled down: the full rate is back at once")
    }

    func testSkippedFrameStaysDue() {
        var pacer = Flight3DPacer()
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 10, nextTimedChangeS: nil), .draw)
        pacer.noteSkippedFrame()
        XCTAssertEqual(pacer.tick(nowS: 10 + 1.0 / 30, nextTimedChangeS: 99), .draw, "nothing was presented: the frame is still owed")
        pacer.noteSkippedFrame()
        XCTAssertEqual(pacer.tick(nowS: 10 + 2.0 / 30, nextTimedChangeS: 99), .draw, "for as long as it takes, with no wait between tries")
        pacer.noteFrame(.idle, nowS: 10 + 2.0 / 30)
        XCTAssertEqual(pacer.tick(nowS: 10 + 3.0 / 30, nextTimedChangeS: 99), .sleep(wakeAtS: 99), "presented: now it may sleep")

        // The same while animating: a skipped frame does not count as the frame of its interval.
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: 20, nextTimedChangeS: nil), .draw)
        pacer.noteFrame(stats(speed: 5, animating: true), nowS: 20)
        XCTAssertEqual(pacer.tick(nowS: 20.1, nextTimedChangeS: nil), .draw)
        pacer.noteSkippedFrame()
        XCTAssertEqual(pacer.tick(nowS: 20.1 + 1.0 / 30, nextTimedChangeS: nil), .draw, "10 fps, but the missed frame is retried on the next tick")

        // A drag's last frame found no slot and the finger lifted: the frame is owed although nothing asks for a rate.
        var dragged = Flight3DPacer()
        dragged.noteTouch(active: true)
        XCTAssertEqual(dragged.tick(nowS: 30, nextTimedChangeS: nil), .draw)
        dragged.noteSkippedFrame()
        dragged.noteTouch(active: false)
        XCTAssertEqual(dragged.targetFps, 0)
        XCTAssertEqual(dragged.tick(nowS: 30 + 1.0 / 30, nextTimedChangeS: nil), .draw)
    }

    // MARK: Thermal governor

    func testThermalSlowedAtOnceExitAfterOneEightyNeverOneFps() {
        var governor = Flight3DThermalGovernor()
        XCTAssertEqual(governor.update(thermalSerious: false, nowS: 0), .normal)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 10), .slowed, "slowed the moment the device says it is hot")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 10), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 189.9), .slowed, "still slowed just short of three minutes")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 190), .exit, "180 s of heat without a break: leave")
        XCTAssertEqual(Flight3DLimits.thermalExitAfterS, 180)

        // The ladder has three rungs and the lowest drawing rate on it is 10: there is no 1 fps tier.
        for phase in [Flight3DThermalPhase.normal, .slowed, .exit] {
            switch phase {
            case .normal, .slowed, .exit: break
            }
        }
        for touching in [false, true] {
            for slow in [false, true] {
                for frame in [Flight3DFrameStats.idle, stats(speed: 0, animating: true), stats(speed: 0.001, animating: false),
                              stats(speed: 9, animating: true), stats(speed: 1_000, animating: true)] {
                    var pacer = Flight3DPacer()
                    pacer.setSlow(slow)
                    pacer.noteTouch(active: touching)
                    pacer.noteFrame(frame, nowS: 0)
                    XCTAssertTrue(slow ? [0, 10].contains(pacer.targetFps) : [0, 10, 15, 30].contains(pacer.targetFps),
                                  "the view is drawn at 10 frames a second or more, or not at all: \(pacer.targetFps)")
                }
            }
        }
    }

    func testThermalClearsBackToNormalBeforeDwell() {
        var governor = Flight3DThermalGovernor()
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 0), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 100), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: false, nowS: 100.5), .normal, "back to normal the moment it clears")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 101), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 280.9), .slowed,
                       "the 180 s are continuous: the count began again at 101, although the device first ran hot at 0")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 281), .exit)

        // A wall clock that steps back restarts the count: the exit comes late, but it comes.
        var stepped = Flight3DThermalGovernor()
        XCTAssertEqual(stepped.update(thermalSerious: true, nowS: 5_000), .slowed)
        XCTAssertEqual(stepped.update(thermalSerious: true, nowS: 1_000), .slowed)
        XCTAssertEqual(stepped.update(thermalSerious: true, nowS: 1_179), .slowed)
        XCTAssertEqual(stepped.update(thermalSerious: true, nowS: 1_180), .exit)
    }

    func testThermalExitLatchesUntilReset() {
        var governor = Flight3DThermalGovernor()
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 0), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 180), .exit)
        XCTAssertEqual(governor.update(thermalSerious: false, nowS: 181), .exit, "cooling does not reopen a view the pilot was told is closed")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 182), .exit)
        XCTAssertEqual(governor.update(thermalSerious: false, nowS: 10_000), .exit)

        governor.reset()
        XCTAssertEqual(governor.update(thermalSerious: false, nowS: 10_001), .normal, "the next attach starts normal")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 10_002), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 10_181), .slowed, "and its count starts afresh")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 10_182), .exit)

        // A reset in the middle of a hot spell forgets the spell so far.
        var again = Flight3DThermalGovernor()
        XCTAssertEqual(again.update(thermalSerious: true, nowS: 0), .slowed)
        again.reset()
        XCTAssertEqual(again.update(thermalSerious: true, nowS: 170), .slowed)
        XCTAssertEqual(again.update(thermalSerious: true, nowS: 200), .slowed)
        XCTAssertEqual(again.update(thermalSerious: true, nowS: 350), .exit)
    }

    func testEntryRefusedWhileSerious() {
        XCTAssertFalse(Flight3DThermalGovernor.entryAllowed(thermalSerious: true), "a hot device does not open the view")
        XCTAssertTrue(Flight3DThermalGovernor.entryAllowed(thermalSerious: false))
    }

    func testThermalExitFiresFromUpdatesWithoutFrames() {
        // A parked aircraft: the inputs never change, the link is paused, no frame is drawn. Only the
        // screen's 1 Hz timer calls the governor.
        var governor = Flight3DThermalGovernor()
        var pacer = Flight3DPacer()
        var exitAtS: Int?
        for second in 1_000 ... 1_400 {
            XCTAssertEqual(pacer.tick(nowS: Double(second), nextTimedChangeS: nil), .sleep(wakeAtS: nil))
            let phase = governor.update(thermalSerious: true, nowS: Double(second))
            if phase == .exit && exitAtS == nil { exitAtS = second }
            XCTAssertEqual(phase, second < 1_180 ? .slowed : .exit, "second \(second)")
        }
        XCTAssertEqual(exitAtS, 1_180, "the exit needs no frame: 180 s after the first hot second")
    }

    // MARK: Watchdog

    private func stalled(now: TimeInterval, input: TimeInterval?, presented: TimeInterval?, build: TimeInterval? = nil,
                         framesExpected: Bool = true) -> Bool {
        Flight3DWatchdog.isStalled(nowS: now, lastInputChangeAtS: input, lastPresentedAtS: presented, buildPendingSinceS: build,
                                   framesExpected: framesExpected)
    }

    func testWatchdogNoFrameTwoSecondsAfterInput() {
        XCTAssertFalse(stalled(now: 101.9, input: 100, presented: nil), "under two seconds is a slow frame, not a stall")
        XCTAssertFalse(stalled(now: 102, input: 100, presented: nil), "exactly two seconds is not yet more than two")
        XCTAssertTrue(stalled(now: 102.1, input: 100, presented: nil), "inputs changed and no frame followed for over 2 s")
        XCTAssertTrue(stalled(now: 102.1, input: 100, presented: 99.9), "a frame from before the change does not show it")
        XCTAssertFalse(stalled(now: 102.1, input: 100, presented: 100), "a frame at the time of the change does")
        XCTAssertFalse(stalled(now: 102.1, input: 100, presented: 100.03))
        XCTAssertTrue(stalled(now: 500, input: 100, presented: 99.9), "and a stall does not cure itself with time")
        XCTAssertFalse(stalled(now: 500, input: 498.5, presented: 99.9), "the newest change is the one that is timed")
        XCTAssertEqual(Flight3DLimits.watchdogNoFrameS, 2)
    }

    func testWatchdogBuildPendingSixSeconds() {
        for framesExpected in [false, true] {
            XCTAssertFalse(stalled(now: 55, input: nil, presented: nil, build: 50, framesExpected: framesExpected))
            XCTAssertFalse(stalled(now: 56, input: nil, presented: nil, build: 50, framesExpected: framesExpected),
                           "exactly six seconds is not yet more than six")
            XCTAssertTrue(stalled(now: 56.1, input: nil, presented: nil, build: 50, framesExpected: framesExpected),
                          "a scene build pending over 6 s is a stall, with or without a scene on screen")
        }
        XCTAssertTrue(stalled(now: 56.1, input: 56, presented: 56.05, build: 50), "even while frames of the old scene still arrive")
        XCTAssertEqual(Flight3DLimits.watchdogBuildS, 6)
    }

    func testWatchdogQuietWhenIdle() {
        XCTAssertFalse(stalled(now: 1_000, input: nil, presented: nil), "nothing ever changed")
        XCTAssertFalse(stalled(now: 1_000, input: nil, presented: 3), "nothing changed since the first frame")
        XCTAssertFalse(stalled(now: 100_000, input: 100, presented: 100.03),
                       "parked for a day with the link paused: the last change was drawn, so nothing is owed")
        XCTAssertFalse(stalled(now: 100_000, input: 100, presented: 100.03, build: nil, framesExpected: false))
    }

    func testWatchdogQuietWhileWaitingForPositionAndDuringBuild() {
        // No scene is adopted yet, so no frame can be expected, however long inputs keep arriving.
        for second in 0 ... 60 {
            let now = 200 + Double(second)
            XCTAssertFalse(stalled(now: now, input: 200, presented: nil, framesExpected: false),
                           "waiting for a position is not a stall (\(second) s)")
            XCTAssertFalse(stalled(now: now, input: now - 0.2, presented: nil, framesExpected: false))
        }
        XCTAssertFalse(stalled(now: 265, input: 200, presented: nil, build: 260, framesExpected: false),
                       "a first build five seconds old is still preparing")
        XCTAssertTrue(stalled(now: 267, input: 200, presented: nil, build: 260, framesExpected: false),
                      "the same build at seven seconds is not")
    }

    func testCoverPrecedenceWaitingThenNotUpdatingThenPreparing() {
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .waitingForPosition, stalled: false), .waitingForPosition)
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .waitingForPosition, stalled: true), .waitingForPosition,
                       "with no position there is nothing to update: say what is being waited for")
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .preparing, stalled: false), .preparing)
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .preparing, stalled: true), .notUpdating,
                       "a build that has gone on too long stops saying it is preparing")
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .none, stalled: false), .none)
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .none, stalled: true), .notUpdating,
                       "a frozen picture is covered, never left looking live")
        XCTAssertEqual(Flight3DWatchdog.cover(engineCover: .notUpdating, stalled: false), .notUpdating)
        XCTAssertEqual(Flight3DWording.cover(Flight3DWatchdog.cover(engineCover: .none, stalled: true)), "Picture not updating")
        XCTAssertEqual(Flight3DWording.cover(Flight3DWatchdog.cover(engineCover: .waitingForPosition, stalled: true)),
                       "Waiting for a GPS position")
    }

    // MARK: Pixel budget

    func testContentScalePhoneAndThirteenInchPadBothTiers() {
        // A 13-inch tablet: 2,752 x 2,064 px native at scale 2, which is 5.7 million pixels.
        let pad = Flight3DPixelBudget.contentScale(widthPt: 1_376, heightPt: 1_032, nativeScale: 2, slow: false)
        XCTAssertEqual(pad, 1.5, accuracy: 0.005)
        XCTAssertEqual(1_376 * pad * 1_032 * pad, Double(Flight3DLimits.pixelBudgetPx), accuracy: 1, "the whole budget and no more")
        let padSlow = Flight3DPixelBudget.contentScale(widthPt: 1_376, heightPt: 1_032, nativeScale: 2, slow: true)
        XCTAssertEqual(padSlow, 1.06, accuracy: 0.005)
        XCTAssertEqual(1_376 * padSlow * 1_032 * padSlow, Double(Flight3DLimits.pixelBudgetSlowPx), accuracy: 1, "half the pixels when hot")
        XCTAssertEqual(Flight3DLimits.pixelBudgetPx, 3_200_000)
        XCTAssertEqual(Flight3DLimits.pixelBudgetSlowPx, 1_600_000)

        // A phone is under the budget at its native scale and keeps it.
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 393, heightPt: 852, nativeScale: 3, slow: false), 3)
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 852, heightPt: 393, nativeScale: 3, slow: false), 3, "either way up")
        let phoneSlow = Flight3DPixelBudget.contentScale(widthPt: 393, heightPt: 852, nativeScale: 3, slow: true)
        XCTAssertEqual(phoneSlow, (1_600_000.0 / (393 * 852)).squareRoot(), accuracy: 1e-9)
        XCTAssertTrue(phoneSlow > 2 && phoneSlow < 3, "hot, even a phone gives up some: \(phoneSlow)")

        // Never coarser than a pixel per point, never finer than the screen.
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 3_000, heightPt: 2_000, nativeScale: 2, slow: true), 1)
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 100, heightPt: 100, nativeScale: 2, slow: false), 2)
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 1_376, heightPt: 1_032, nativeScale: 1, slow: false), 1)
        // A view that has not been laid out has no area: it gets the screen's scale, not a division by zero.
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 0, heightPt: 0, nativeScale: 3, slow: false), 3)
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 800, heightPt: 0, nativeScale: 2, slow: true), 2)
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 800, heightPt: 600, nativeScale: .nan, slow: false), 1,
                       "a screen scale that is not a number is one pixel per point")
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: 800, heightPt: 600, nativeScale: 0.5, slow: false), 1)
    }

    // MARK: Release-only: the guards behind the asserts

    #if !DEBUG
    /// In a debug build a clock that is not a number stops at its assert. In a release build nothing traps,
    /// a frame too many is drawn rather than none, and the thermal count is left as it was.
    func testReleaseFallbacksNeverTrap() {
        var pacer = Flight3DPacer()
        pacer.noteDirty()
        XCTAssertEqual(pacer.tick(nowS: .nan, nextTimedChangeS: nil), .draw)
        pacer.noteFrame(stats(speed: 100, animating: true), nowS: .nan)
        XCTAssertEqual(pacer.tick(nowS: 7, nextTimedChangeS: nil), .draw, "a frame noted at no time does not block the next")
        pacer.noteFrame(stats(speed: .nan, animating: true), nowS: 7)
        XCTAssertEqual(pacer.targetFps, 10, "a speed that is not a number is not a fast one")
        pacer.noteFrame(stats(speed: .nan, animating: false), nowS: 7)
        XCTAssertEqual(pacer.targetFps, 0)

        var governor = Flight3DThermalGovernor()
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 100), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: .nan), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: .infinity), .slowed)
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 279), .slowed, "the count still runs from 100")
        XCTAssertEqual(governor.update(thermalSerious: true, nowS: 280), .exit)

        XCTAssertFalse(stalled(now: .nan, input: 100, presented: nil, build: 50))
        XCTAssertEqual(Flight3DPixelBudget.contentScale(widthPt: -800, heightPt: -600, nativeScale: 2, slow: false), 2,
                       "a negative size is no area, not a positive one")
    }
    #endif
}
