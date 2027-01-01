import Foundation

// When to draw, when to stop, and when to admit the picture has stopped. Four small state machines, all
// driven by a time the caller passes in, so every branch can be walked by a test with a fake clock: the
// pacer (how many frames a second), the thermal governor (slow down, then leave), the watchdog (is the
// picture frozen) and the pixel budget (how large a drawable).

enum Flight3DPaceDecision: Equatable, Sendable {
    case draw
    case skip
    case sleep(wakeAtS: TimeInterval?)               // pause the display link; wake at the time, or on input
}

/// Decides, on each display-link tick, whether this tick draws a frame.
///
/// The house rule is 30 frames a second at most and about none when nothing moves. So the rate follows what
/// the LAST frame showed: fast motion on screen gets 30, slow motion 15, an animation nobody can see moving
/// 10, and a frame that moved nothing and expects nothing is the last one. There is no run of settle frames
/// after it: the link is paused, and input (`noteDirty`) or the one wake timer starts it again.
///
/// ⚠️ A frame is only finished when the caller says so with `noteFrame`. A tick that answered `.draw` but
/// presented nothing must be reported with `noteSkippedFrame`, or the change it was meant to show is never
/// drawn and the picture is stale while looking live.
struct Flight3DPacer: Sendable {
    /// How much earlier than its interval a frame may be drawn. Display-link ticks arrive a millisecond or
    /// so early as often as late; with no slack, a 30 Hz tick that comes 0.1 ms early is skipped and 30
    /// frames a second become 15. An eighth of the fastest interval (about 4 ms) absorbs that and still
    /// refuses the extra ticks of a link that runs at 60 or 120 Hz, so the cap of 30 holds on any link.
    private static let tickSlackS = 1.0 / Double(8 * Flight3DLimits.fpsFast)

    private var dirty: Bool
    private var touching: Bool
    private var slow: Bool
    private var lastDrawS: TimeInterval
    private var lastStats: Flight3DFrameStats

    /// Nothing to draw and nothing drawn yet: the first tick sleeps, and the first `noteDirty` draws at once.
    init() {
        dirty = false
        touching = false
        slow = false
        lastDrawS = -.infinity
        lastStats = .idle
        targetFps = 0
    }

    /// Inputs, scene, size, theme, camera command.
    mutating func noteDirty() { dirty = true }

    mutating func noteTouch(active: Bool) {
        touching = active
        refreshTarget()
    }

    /// A frame was presented at `nowS`: nothing is owed, and its stats set the rate from here.
    mutating func noteFrame(_ stats: Flight3DFrameStats, nowS: TimeInterval) {
        assert(nowS.isFinite, "the clock is a finite number of seconds")
        dirty = false
        lastStats = stats
        if nowS.isFinite { lastDrawS = nowS }
        refreshTarget()
    }

    /// Nothing was presented (no frame slot): the frame stays due.
    mutating func noteSkippedFrame() { dirty = true }

    mutating func setSlow(_ on: Bool) {
        slow = on
        refreshTarget()
    }

    /// 30 / 15 / 10 / 0 frames a second from the last frame's screen speed; 10 at most when slow; touch = 30.
    private(set) var targetFps: Int

    /// `.draw` when a frame is owed or wanted and its interval has passed, `.skip` when it has not yet, and
    /// `.sleep` (carrying the next time-driven change, if any) when nothing is owed or wanted.
    ///
    /// A frame owed while idle is paced as 30: it draws on the next tick. A clock that is not a number or
    /// that stepped back draws rather than waits: a frame too many costs less than a picture that stops.
    mutating func tick(nowS: TimeInterval, nextTimedChangeS: TimeInterval?) -> Flight3DPaceDecision {
        assert(nowS.isFinite, "the clock is a finite number of seconds")
        guard dirty || targetFps > 0 else { return .sleep(wakeAtS: nextTimedChangeS) }
        var fps = targetFps > 0 ? targetFps : Flight3DLimits.fpsFast
        if slow { fps = min(fps, Flight3DLimits.fpsSlow) }
        assert(fps >= Flight3DLimits.fpsSlow && fps <= Flight3DLimits.fpsFast, "a wanted frame is paced at 10 to 30")
        let elapsedS = nowS - lastDrawS
        let due = !(elapsedS >= 0) || elapsedS >= 1 / Double(fps) - Self.tickSlackS
        return due ? .draw : .skip
    }

    /// The one place the rate is decided, run whenever something it depends on changes.
    private mutating func refreshTarget() {
        var fps = 0
        let speed = lastStats.maxScreenSpeedPtPerS
        if touching {
            fps = Flight3DLimits.fpsFast
        } else if lastStats.isAnimating || speed > 0 {
            if speed >= Flight3DLimits.speedFastPtPerS {
                fps = Flight3DLimits.fpsFast
            } else if speed >= Flight3DLimits.speedSteadyPtPerS {
                fps = Flight3DLimits.fpsSteady
            } else {
                fps = Flight3DLimits.fpsSlow
            }
        }
        if slow { fps = min(fps, Flight3DLimits.fpsSlow) }
        assert(fps == 0 || fps >= Flight3DLimits.fpsSlow, "the view is drawn at 10 frames a second or not at all")
        assert(fps <= Flight3DLimits.fpsFast, "never more than the house cap")
        targetFps = fps
    }
}

enum Flight3DThermalPhase: Equatable, Sendable {
    case normal
    case slowed                                      // 10 fps, fills off, pixel budget halved, chip
    case exit                                        // leave to the chart now and say Flight3DWording.hot
}

/// What a hot device does to the view: slow it at once, and close it if the heat does not pass.
///
/// There is no third, slower tier. A picture at one frame a second looks alive and is up to a second old;
/// leaving to the chart and saying why is the honest end of the ladder.
///
/// ⚠️ `.exit` latches. The app closes the view on it, and only `reset()`, called when the view is next
/// attached, brings the governor back; otherwise a device that cooled for a moment would reopen a view the
/// pilot has been told is closed.
struct Flight3DThermalGovernor: Sendable {
    private var phase: Flight3DThermalPhase
    /// When the current unbroken hot spell began; nil while not hot.
    private var seriousSinceS: TimeInterval?

    init() {
        phase = .normal
        seriousSinceS = nil
    }

    /// normal -> slowed the moment thermalSerious is true; slowed -> exit after thermalExitAfterS continuous;
    /// slowed -> normal the moment it clears. After exit it stays exit until `reset()`.
    ///
    /// Called from the draw tick and from a 1 Hz timer, so the exit does not depend on frames being drawn.
    /// A clock that stepped back restarts the count (the exit comes late, never early, and never not at
    /// all); one that is not a number is asserted and leaves the count as it was.
    mutating func update(thermalSerious: Bool, nowS: TimeInterval) -> Flight3DThermalPhase {
        assert(nowS.isFinite, "the clock is a finite number of seconds")
        if phase == .exit { return .exit }
        guard thermalSerious else {
            seriousSinceS = nil
            phase = .normal
            return .normal
        }
        phase = .slowed
        guard nowS.isFinite else { return .slowed }
        guard let sinceS = seriousSinceS, nowS >= sinceS else {
            seriousSinceS = nowS
            return .slowed
        }
        if nowS - sinceS >= Flight3DLimits.thermalExitAfterS { phase = .exit }
        assert(phase != .normal, "a hot device is never drawn at the full rate")
        return phase
    }

    mutating func reset() {
        phase = .normal
        seriousSinceS = nil
    }

    /// The view is not opened on a hot device: it would be slowed at once and closed three minutes later.
    static func entryAllowed(thermalSerious: Bool) -> Bool { !thermalSerious }
}

/// Catches the one failure the pilot cannot see: a picture that has stopped but still looks live.
///
/// It lives outside the renderer and looks only at times the controller records, so it still works when
/// the renderer is the thing that is stuck.
enum Flight3DWatchdog {
    /// True when (framesExpected AND inputs changed more than watchdogNoFrameS ago with no frame presented
    /// since), or a scene build has been pending longer than watchdogBuildS. `framesExpected` is true only when
    /// a scene is adopted and a position exists: waiting for GPS and a first build are not stalls.
    ///
    /// A frame counts as an answer to an input when it was presented at or after the input's time. With no
    /// input change on record, or a clock that is not a number, nothing is stalled.
    static func isStalled(nowS: TimeInterval, lastInputChangeAtS: TimeInterval?, lastPresentedAtS: TimeInterval?,
                          buildPendingSinceS: TimeInterval?, framesExpected: Bool) -> Bool {
        assert(nowS.isFinite, "the clock is a finite number of seconds")
        if let pendingSinceS = buildPendingSinceS, nowS - pendingSinceS > Flight3DLimits.watchdogBuildS { return true }
        guard framesExpected, let changedAtS = lastInputChangeAtS else { return false }
        let unanswered = (lastPresentedAtS ?? -.infinity) < changedAtS
        return unanswered && nowS - changedAtS > Flight3DLimits.watchdogNoFrameS
    }

    /// What the screen covers the picture with. Precedence: waitingForPosition, then notUpdating when stalled,
    /// then the engine's own cover (preparing or none).
    ///
    /// Waiting for a position comes first because it is not a fault and has its own sentence. A stall comes
    /// before "preparing" so that a first build that never finishes stops saying it is preparing.
    static func cover(engineCover: Flight3DCover, stalled: Bool) -> Flight3DCover {
        if engineCover == .waitingForPosition { return .waitingForPosition }
        return stalled ? .notUpdating : engineCover
    }
}

/// How many drawable pixels the view may have. With 4x MSAA and a depth buffer every pixel is paid for
/// several times over, and a 13-inch tablet at its native scale would ask for 5.7 million of them.
enum Flight3DPixelBudget {
    /// A drawable is never coarser than one pixel per point.
    private static let minScale = 1.0

    /// min(nativeScale, sqrt(budget / (widthPt x heightPt))), never below 1. budget = pixelBudgetSlowPx when slow.
    ///
    /// A view with no area yet (a normal state) gets the native scale. A native scale that is not a number,
    /// or below 1, is taken as 1; a negative size is asserted and treated as no area.
    static func contentScale(widthPt: Double, heightPt: Double, nativeScale: Double, slow: Bool) -> Double {
        assert(!(widthPt < 0) && !(heightPt < 0), "a view has no negative size")
        let native = nativeScale.isFinite && nativeScale > minScale ? nativeScale : minScale
        let areaPt2 = widthPt * heightPt
        guard widthPt > 0, heightPt > 0, areaPt2.isFinite else { return native }
        let budgetPx = Double(slow ? Flight3DLimits.pixelBudgetSlowPx : Flight3DLimits.pixelBudgetPx)
        let scale = max(minScale, min(native, (budgetPx / areaPt2).squareRoot()))
        assert(scale >= minScale && scale <= native, "the scale stays between one pixel per point and the screen's own")
        return scale
    }
}
