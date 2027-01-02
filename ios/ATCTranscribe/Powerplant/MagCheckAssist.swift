import Foundation

/// Run-up magneto check, measured by ear. The pilot sets run-up RPM and goes through the switch as the
/// checklists do: BOTH, one mag, back to BOTH, the other mag, and back to BOTH. Each is tapped on the screen and
/// held until it is read. Each mag's RPM and tones are compared with the BOTH read right before it.
///
/// This is the cleanest use of the listener: on the ground, at a known power setting, with the pilot
/// watching the tach. It needs no flight baseline, because BOTH is the baseline.
///
/// The listener hears the engine. It does not see the switch or the throttle, and the tap and the switch never
/// move together. So:
///  1. **A reading** is `steadyWindows` windows, all of them sound from after the tap, whose RPM agrees within
///     `steadySpanRPM`. Windows whose RPM cannot be trusted are skipped.
///  2. **Each mag is read between two BOTHs that agree.** The drop is measured from the one before, so a mag cannot be
///     selected without it: against an older BOTH, a throttle that creeps or was set again looks like a drop, and
///     hides a mag that stays live. The one after shows a throttle that moved and stayed there.
///  3. **A mag that still shows BOTH's RPM** usually means that the switch has not been turned yet. It is
///     believed after `doubtWindows` more, so a mag that stays live is still reported, with the average of all
///     that was heard: in gusts it looks like a small drop for seconds at a time. If RPM falls before
///     that, either the switch was turned late, or it has left a live mag for the other one, whose drop would
///     hide the live one. If RPM falls and comes back, or the engine goes quiet and comes back (`silentDB`), the switch left
///     too early, or the engine quit. Neither is believed: the
///     pilot taps the mag again, which says that the switch is on it now. A mag tapped straight from the other
///     one, before that was read, waits `doubtWindows` more too: the drop may still be the other one's. Tapping
///     it twice does not change that. Once the screen has sent the switch back to BOTH (`isOverdue`), BOTH's RPM is no longer
///     taken for a mag without a drop.
///  4. **Two BOTHs agree** when the second is at most `nearBothRPM` above the first, and below it by no more than that and
///     half of the mag's drop. If it is still not after `strangeWindows` more, the switch is on the mag or the throttle
///     moved, and the screen says so. From then on the mag has to be read again, even if RPM comes back: its drop may have
///     been the throttle. A second tap on BOTH takes the new RPM as BOTH.
///  5. **A mag is final** `refineWindows` after it is read. Whatever RPM does then is the switch leaving or
///     the throttle closing.
///  6. **BOTH counts only while RPM stays with it.** Slow wander and creep are followed, and so is a small rise: no
///     switch position gives more than BOTH. A big one means that the throttle moved, and far lower that it was
///     closed. A little lower is the throttle too, or the switch already turned to a mag, so BOTH stands until
///     nothing like it was heard for `bothLasts` windows: the pilot may answer the radio before tapping. Then BOTH
///     has to be tapped again. If it was the throttle, the BOTH after the mag shows it.
///  7. **Sound that is too loud for the microphone** still has the right RPM, but not the right tones, so
///     such windows count for the drops and not for `roughness`.
///  8. **The run ends with the BOTH after the second mag.** A forgotten tap does not hold it up: RPM that comes back up to
///     BOTH from a clear drop (`backShare`, and more than `moveRPM`) ends it too. That is the switch or the throttle, which
///     a tap would not tell apart either. Once both mags are read, only rule 4 takes a reading away. If no BOTH comes, the
///     run still ends, and the result says so (`Closing`): after `doubtWindows` windows, counted together, whose RPM no
///     switch position gives or that sound like an idle (`isIdle`); at a gap in the sound; or `lastBothLasts` windows after
///     the mag was read or BOTH was tapped.
/// A run starts from nothing, and so does one with a gap in the sound before both mags are read (`interrupt`).
///
/// Known limits:
///  - A tap is taken at its word. A pilot who taps one mag and turns to the other, or who leaves a live mag for the other one
///    within 3 seconds of the tap, gives it the other one's drop. To wait longer there would cost everybody who turns the
///    switch first and then taps 10 seconds on each mag instead of 4.
///  - A throttle that sinks after BOTH leaves no trace when it is set back before the BOTH after the mag, or within about 5
///    seconds of its tap, or when it is pushed up on the mag. The tach shows it.
///  - An idle at a half, a third or two thirds of BOTH's RPM is now and then taken for BOTH.
///  - An engine that quits on a mag cannot be told from a switch that left too early or a throttle that closed. So a mag that was
///    left before it was read is remembered (`unfinished`), and the screen says what it means if the engine quit on it. The pilot
///    turns the switch first and then taps, so the engine can quit while BOTH is still selected (`mayHaveQuit`).
///  - On a twin nothing is said about how the mags sound (`comparesSound`), and with electronic ignition a mag that stays live
///    is no finding (`judgesNoDrop`).
///
/// CODING STANDARD: Power of Ten. Everything lives in fixed buffers allocated at init: the readings, the
/// BOTH that each mag is compared with, and a ring of the last `steadyWindows` windows.
struct MagCheckAssist {
    enum Position: Int, CaseIterable { case both = 0, left, right }

    /// What is allowed at most, in crankshaft RPM. Many POHs allow less, so drops within these are no pass: the screen sends the pilot to
    /// the POH with them.
    struct Limits: Equatable {
        let maxDropRPM: Double
        let maxDifferenceRPM: Double

        /// Lycoming SI 1132B.
        static let lycoming = Limits(maxDropRPM: 175, maxDifferenceRPM: 50)

        /// nil where the maker's own limits count. A geared crankshaft turns faster. An electronic ignition alone loses less RPM
        /// than a mag, so the two sides differ by more (measured by Aviation Consumer: 10 RPM on one, 110 on the mag beside it). And
        /// radials are allowed far less: 100 RPM on an R-985, 65 on a DC-3.
        static func of(_ engine: PowerplantSpec) -> Limits? {
            engine.gearRatio == 1 && engine.ignition == .magnetos && !engine.isRadial ? .lycoming : nil
        }
    }

    enum Finding: Equatable {
        case dropExceeds(Position, dropRPM: Double)
        case differenceExceeds(differenceRPM: Double)
        case noDrop(Position)
        case rougherOn(Position, riseDB: Double)
        /// Each mag is rougher than BOTH, so comparing them with each other shows nothing.
        case bothRougher(riseDB: Double)
    }

    /// Why the selected position is not read yet, when it takes more than holding steady. The screen says
    /// what to do about it.
    enum Wait: Equatable {
        /// Far below run-up RPM.
        case tooLow
        /// The mag shows BOTH's RPM (rule 3).
        case noDrop
        /// The mag was tapped straight from the other one, before that was read (rule 3).
        case crossed
        /// The mag showed BOTH's RPM for a while, and then RPM fell (rule 3).
        case fellLate
        /// The mag's RPM fell, and came back up before it was read (rule 3).
        case leftEarly
        /// BOTH does not show the RPM of the last BOTH (rule 4).
        case notBack
        /// BOTH was read and RPM has fallen since: the switch may be on a mag already (rule 6).
        case fell
    }

    /// One mag's RPM and the BOTH read before it.
    struct MagReading: Equatable {
        let both: Double
        let rpm: Double
        var drop: Double { both - rpm }
    }

    /// What BOTH did after the last mag (rules 2 and 8).
    enum Closing: Equatable {
        /// It agreed with the BOTH before that mag.
        case back
        /// It was not read any more.
        case notHeard
        /// It was read, and it was this RPM.
        case differs(Double)
    }

    struct Summary: Equatable {
        let left: MagReading
        let right: MagReading
        /// The mag that was read last. Only its reading depends on `closing`: the other one has a BOTH after it.
        let last: Position
        let closing: Closing
        /// The limits that the drops were held to; nil when this engine has none here.
        let limits: Limits?
        let findings: [Finding]
        /// What was checked: some findings are not made on every engine.
        var engine = PowerplantSpec()
        var difference: Double { abs(left.drop - right.drop) }
        var isConfirmed: Bool { closing == .back }
        var isClean: Bool { findings.isEmpty && isConfirmed }
        var lastReading: MagReading { last == .left ? left : right }
    }

    /// Each position's order comb, averaged over the windows of its reading (power mean per line, dB re
    /// the mean firing line). The result screen draws these side by side, so "rougher on the right
    /// mag" is visible as the right panel's between-firing lines standing up, not just a sentence.
    struct Comb: Equatable {
        let kinds: [EngineDisplayFrame.Kind]
        /// [position][slot], NaN where the line was never in band.
        let lineDB: [[Double]]
        /// [position][slot] The BOTH that the position is compared with.
        let referenceDB: [[Double]]
        /// [position] How much rougher each mag is than BOTH and the other mag, or than BOTH alone when
        /// `isBothRougher`, dB (`roughness`). NaN for BOTH, and for both mags when they cannot be compared:
        /// the sound was too loud.
        let riseDB: [Double]
        let isBothRougher: Bool
        var isCompared: Bool { riseDB[Position.left.rawValue].isFinite && riseDB[Position.right.rawValue].isFinite }
    }

    /// 3.5 s of sound: a 2 s window and three 0.5 s hops.
    static let steadyWindows = 4
    /// This and the other tolerances are for an engine that turns as fast as its prop. Gusts move the prop, and a geared
    /// crankshaft moves with it by more RPM, so there this one and `moveRPM` are larger by the gearing.
    static let steadySpanRPM = 12.0
    /// Some pilots tap a mag and turn the switch only seconds later. A live mag takes 8.5 s to find.
    static let doubtWindows = 10
    static let refineWindows = 3
    /// 2 s. A pilot who taps BOTH first turns the switch meanwhile, and would have to read each mag twice. The price is in the
    /// known limits: a throttle that is set back by the tach in these seconds.
    static let strangeWindows = 4
    /// 20 to 25 s: now and then a tick brings no window.
    static let bothLasts = 40
    /// After 6 s without the engine the screen says so.
    static let unheardWindows = 12
    /// 20 s after the tap. A healthy mag is read in less than 9. Nobody should wait longer for it: the plugs of the other mag do not
    /// fire meanwhile, and can foul.
    static let overdueWindows = 30
    /// A minute. A radio call after the last mag fits in, and no check stays open for ever.
    static let lastBothLasts = 120
    /// RPM within this of BOTH may be BOTH: in gusts RPM wanders that much between two readings.
    static let nearBothRPM = 35.0
    /// RPM this far from a reading is the switch or the throttle moving, not wander.
    static let moveRPM = 25.0
    /// Without a tap on BOTH, RPM has to come back up by this share of the mag's drop. In gusts it goes up by half of
    /// a small one by itself.
    static let backShare = 0.7
    /// Where a run-up can be, as a share of redline. Narrower than 2:1, so half and double the true RPM
    /// are never both in it. RPM outside is found when it fits clearly better (`EngineAnalyzer`). A Cub that stands at full throttle turns
    /// 0.92 of redline, and nobody checks the mags higher.
    static let runUpShare = 0.50...0.93
    /// The same for engines that turn fast and are checked low: a Rotax 915 at 2,500 RPM of 5,800, a ULPower at 1,500 of 3,300, a
    /// converted VW from 1,600 of 3,400. A Rotax 912 is checked at 4,000 and warms up at 2,500, so that is no run-up there.
    static let lowRunUpShare = 0.40...0.78
    /// A six with two blades fires three times a turn and chops the air twice, so one and a half times its RPM fits the sound nearly as
    /// well. There the top is lower, in both ranges: below one and a half times the usual run-up of nearly all of them. Of 6,000 simulated
    /// checks of 20 engines 19 were read wrong without this and 7 with it, 6 of them of a Franklin at 1,600 RPM, and then the screen asks for
    /// the tachometer. With a top of 0.85 there were 3, but an O-540 that is checked at 0.85 got no result in 7 of 300 (2026-12-31).
    static let sixTop = 0.87, lowSixTop = 0.67
    /// Where one mag usually is, as a share of BOTH. Narrower than 3:2 too, and it leaves out 3/4: on a mag
    /// that brings no drop that is right at BOTH's own 3/4, which fits the sound of some engines.
    static let magShare = 0.77...1.05
    /// Below this share of BOTH the throttle was closed: an engine that runs this badly on one mag stops.
    static let closedShare = 0.60
    /// Above this share of BOTH the throttle was opened on purpose: it did not creep.
    static let openedShare = 1.15
    /// An idle: the firing tones are this much quieter than in the run-up, dB, and the tones between them are higher by
    /// `idleDB` next to them. Half of an idle's own firing tones lie between those of twice its RPM. Quieter alone is not
    /// enough: a hand on the microphone or a device that was moved makes everything quieter. In simulation (2026-12-30)
    /// this knew 95% of the idle windows that were misread as BOTH's RPM, and called none of 929 windows on BOTH an idle.
    static let quieterDB = 2.0
    static let idleDB = 3.0
    /// An engine that does not fire: a window that cannot be trusted, with firing tones this much quieter than on BOTH, dB. In
    /// simulation (2026-12-30) 208 of 210 engines that quit for 2 s had one. A voice or wind makes no tone quieter: none of 1,470
    /// mags without a drop or with one of 5% had one.
    static let silentDB = 6.0
    /// RPM fell before the tap on a mag, and is up again by more than this share of `nearBothRPM`: the switch has left that mag, or the
    /// engine quit on it. In simulation (2026-12-31) 0.5 and 0.7 stopped none of 1,008 healthy mags with small drops, and let an engine
    /// that had quit pass in the same 6 of 224 cases as less would. 0.3 stopped 3, and 1 let 9 pass.
    static let returnShare = 0.6
    /// A window whose confidence is below this share of the best one in its reading had RPM changing in it: the
    /// key was just turned, or the throttle is closing. Its RPM still agrees, but its tones are smeared, and
    /// a healthy mag looks rough.
    static let clearShare = 0.85
    /// Less than this on a mag is "no drop": the classic sign of a broken P-lead on the OTHER mag, which
    /// then stays live when the switch should have turned it off. Two readings of the same RPM differ by
    /// up to about 15, because a run-up is never perfectly steady, so a smaller limit would let it through.
    static let minDropRPM = 20.0
    /// With a gearbox this one and `nearBothRPM` grow by this factor at most, because they tell a mag from BOTH, and healthy Rotax
    /// 912s drop by as little as 50 to 75 at 4,000 RPM (their owners' figures). In simulated gusts (2026-12-30) it finds 230 of 240
    /// live mags, and blames 13 of 240 healthy ones with such drops. By the full gearing it would be 238 and 125.
    static let mostGearing = 1.4
    /// A mag this much rougher (see `roughness`, dB) than BOTH and the other mag suggests a fouled
    /// plug: on that mag the cylinder has no working spark.
    static let roughnessRiseDB = 5.5
    /// The same for both mags against BOTH alone. Higher, because the RPM drop itself moves tones (see
    /// `roughness`).
    static let bothRiseDB = 6.5
    /// Roughness looks at the lines up to order 4: wind hides the higher ones.
    static let roughSlots = 8
    /// A line this far below its neighboring firing lines is too weak to be a missing cylinder (one of
    /// eight leaves about -17 dB), so how much it moves does not matter.
    static let faintDB = -38.0

    private static let slots = EngineDisplayFrame.slots

    /// On a twin the other engine's tones get in between those of the one that is checked. In 1,000 simulated checks of healthy
    /// twins (2026-12-30) 86 looked like a fouled plug, and 5 of 1,000 with one engine.
    static func comparesSound(_ engine: PowerplantSpec) -> Bool { engine.engineCount == 1 }

    /// An electronic ignition alone can lose no RPM at all, so no drop is not a finding there. A mag that stays live looks the
    /// same, and the screen says that.
    static func judgesNoDrop(_ engine: PowerplantSpec) -> Bool { engine.ignition == .magnetos }

    static func runUp(_ engine: PowerplantSpec) -> ClosedRange<Double> {
        assert(engine.gearRatio > 0)
        let isLow = engine.gearRatio < 0.4 || (engine.gearRatio == 1 && engine.rpmMax > 3_000), range = isLow ? lowRunUpShare : runUpShare
        guard engine.cylinders == 6, engine.propBlades == 2, engine.gearRatio == 1 else { return range }
        return range.lowerBound...(isLow ? lowSixTop : sixTop)
    }

    /// Less than this is no drop, in whole RPM of the crankshaft.
    static func minDrop(_ engine: PowerplantSpec) -> Double {
        assert(engine.gearRatio > 0)
        return (minDropRPM * min(1 / engine.gearRatio, mostGearing)).rounded()
    }

    let engine: PowerplantSpec
    let limits: Limits?
    /// Where BOTH can be, as a share of redline.
    let runUp: ClosedRange<Double>
    // The tolerances at this engine's crankshaft.
    private let steadySpan: Double
    private let nearBoth: Double
    private let move: Double
    private let minDrop: Double
    /// The position the pilot last tapped; nil before the first tap, once the run is over, and while BOTH
    /// has to be tapped again. Nothing is recorded while it is nil.
    private(set) var position: Position?
    /// Why BOTH has to be tapped again (rule 6).
    enum Loss {
        /// RPM moved away from it.
        case changed
        /// The engine is not heard any more.
        case notHeard
        /// RPM fell below `closedShare` on a mag, or the engine was quiet: the throttle was closed, or the engine hardly runs on a
        /// mag (`unfinished`).
        case fellFar
    }
    /// The BOTH that was read is not the engine's RPM any more; nil while it stands.
    private(set) var loss: Loss?
    /// The mag on which the engine may have quit, until it is read. Nobody should turn the switch to it again then. It is the last
    /// one that was left before it was read. `.both`: the engine was quiet before a mag was tapped, so nobody knows which it was.
    private(set) var unfinished: Position?
    /// The selected position is read and RPM has not moved since: the pilot can go on.
    private(set) var isRead = false
    private(set) var wait: Wait?
    /// Set when the run has ended (rule 8): time to `finish()`.
    private(set) var closing: Closing?
    private var isOver = false

    // Readings, by position. `bothRPM` is the BOTH each mag is compared with.
    private var rpm = [Double](repeating: .nan, count: 3)
    private var bothRPM = [Double](repeating: .nan, count: 3)
    /// By position, then the BOTH before LEFT and the BOTH before RIGHT.
    private var combDB = [Double](repeating: .nan, count: 5 * MagCheckAssist.slots)
    private var combKinds = [EngineDisplayFrame.Kind](repeating: .between, count: MagCheckAssist.slots)

    /// What a new BOTH has to match (rule 4); NaN when any RPM will do.
    private(set) var lastBoth = Double.nan
    /// The mag that was selected between that BOTH and this one, or that was read last.
    private var lastMag: Position?
    /// The pilot says that the switch is on BOTH, although RPM does not match.
    private var isInsisted = false
    /// The RPM that did not match, at first or still.
    private var otherBoth = Double.nan
    /// The mag whose reading rule 4 threw out, until a mag is read again. The screen says why it is gone.
    private(set) var thrownOut: Position?

    // The visit: everything since the last tap.
    private var hasReading = false
    /// The reading had to wait out rule 3: no drop.
    private var isDoubtful = false
    private var fallenTo = Double.infinity      // the lowest RPM of this visit, once well below BOTH
    private var isLate = false                  // it fell only after showing BOTH's RPM for a while
    /// The screen asked for this mag to be tapped again. Not over when RPM moves, as `wait` is: the pilot turns
    /// the switch first, and then taps.
    private var isTapAsked = false
    private var hasLeft = false                 // it fell, and came back up before it was read
    private var hasBeenQuiet = false            // the engine did not fire for a moment (`silentDB`)
    private var dipTo = Double.infinity         // the lowest RPM since BOTH was read, once as low as on a mag, also before this tap
    private var sinceReading = 0
    private var sinceHeard = 0          // windows since one that fits BOTH
    private var unheard = 0             // windows since one whose RPM could be trusted
    private var visit = 0               // windows since the tap, up to `overdueWindows`
    // Since the mag that was read last (rule 8).
    private var sinceMag = 0
    private var offSwitch = 0           // windows with an RPM that no switch position gives, or of an idle
    private var wasOff = false          // there was such an RPM
    /// On the last BOTH and the mag after it, dB: how loud the firing tones were at least, and how high the tones between them
    /// were next to them at most (`isIdle`).
    private var runUpDB = Double.nan
    private var runUpBetweenDB = Double.nan
    private var newestDB = Double.nan
    private var newestBetweenDB = Double.nan
    private var doubts = 0
    private var doubtSum = 0.0          // of the RPM of those windows
    private var isCrossed = false       // tapped straight from the other mag, which was not read
    private var crossed = 0             // steady windows below BOTH since then
    private var recentRPM = [Double](repeating: .nan, count: MagCheckAssist.steadyWindows)
    /// Of the windows whose tones count; 0 for one that was too loud (rule 7).
    private var recentConfidence = [Double](repeating: 0, count: MagCheckAssist.steadyWindows)
    private var recentComb = [Double](repeating: .nan, count: MagCheckAssist.steadyWindows * MagCheckAssist.slots)
    private var recentCount = 0
    private var newest = 0

    init(_ engine: PowerplantSpec = PowerplantSpec()) {
        runUp = MagCheckAssist.runUp(engine)
        assert(runUp.upperBound < 2 * runUp.lowerBound, "half and double are never both in reach")
        assert(MagCheckAssist.magShare.upperBound < 1.5 * MagCheckAssist.magShare.lowerBound)
        assert(PowerplantSpec.gearRatioRange.contains(engine.gearRatio))
        self.engine = engine
        limits = .of(engine)
        steadySpan = MagCheckAssist.steadySpanRPM / engine.gearRatio
        nearBoth = MagCheckAssist.nearBothRPM * min(1 / engine.gearRatio, MagCheckAssist.mostGearing)
        move = MagCheckAssist.moveRPM / engine.gearRatio
        minDrop = MagCheckAssist.minDrop(engine)
        assert(minDrop < nearBoth && steadySpan < move)
    }

    // MARK: taps

    /// Rule 2: BOTH first, and again after a mag is read. A mag that is selected but not read yet may have been
    /// tapped by mistake, so the other one can still be.
    func canSelect(_ p: Position) -> Bool {
        if isOver || closing != nil { return false }
        return p == .both || (rpm[0].isFinite && (position == .both || !hasReading))
    }

    /// The pilot tapped a position. Returns whether the tap counts: then the caller must also drop any sound heard
    /// before it. A mag's reading from an earlier visit stays until a new one replaces it.
    @discardableResult
    mutating func select(_ p: Position) -> Bool {
        guard canSelect(p) else { return false }
        assert(p == .both || rpm[0].isFinite, "rule 2")
        // Rule 3: a second tap that the screen did not ask for says nothing about the switch.
        if isCrossed && p == position && !isTapAsked { return false }
        isCrossed = p != .both && position != .both && position != p
        let wasQuiet = hasBeenQuiet, before = dipTo, wasOnBoth = p != .both && position == .both && hasReading
        leave(for: p)
        if p == .both { expectBoth() }
        position = p
        loss = nil
        forgetVisit()
        if wasOnBoth { hasBeenQuiet = wasQuiet; dipTo = before }       // the switch was turned first: that was this mag already
        return true
    }

    /// Another position is tapped, or BOTH is lost (nil). What hints at an engine that quit is kept (`unfinished`).
    private mutating func leave(for next: Position?) {
        assert(!isOver && closing == nil)
        guard let position, !(hasReading && position != .both) else { return }
        if position == .both {
            if hasReading && hasBeenQuiet && (next ?? .both) == .both { unfinished = .both }     // a tap on a mag says which it was
        } else if next != position {
            unfinished = position
            // From an earlier visit. A mag on which RPM falls and comes back, or the engine goes quiet, is not read.
            if hasLeft || hasBeenQuiet { forgetReading(position) }
        }
    }

    /// Rule 4: what the BOTH that was just tapped has to match.
    private mutating func expectBoth() {
        assert(!isOver)
        sinceMag = 0        // the last BOTH gets its minute from here
        if position == .both {
            if otherBoth.isFinite { isInsisted = true }     // it did not match, so any RPM will do now: the throttle was set
        } else {
            lastBoth = position == nil ? .nan : rpm[0]
            lastMag = position
            isInsisted = false
            otherBoth = .nan
        }
        rpm[0] = .nan
        assert(!isInsisted || position == .both, "only a second tap on BOTH insists")
    }

    private mutating func forgetVisit() {
        isRead = false
        wait = nil
        hasReading = false
        isDoubtful = false
        fallenTo = .infinity
        isLate = false
        isTapAsked = false
        hasLeft = false
        hasBeenQuiet = false
        dipTo = .infinity
        sinceReading = 0
        sinceHeard = 0
        unheard = 0
        visit = 0
        doubts = 0
        doubtSum = 0
        crossed = 0
        recentCount = 0
        assert(!isComplete, "a run never ends without a reading from this visit")
    }

    /// The microphone stopped, so nobody knows what the engine did since. Returns true when a run that had
    /// readings has to start over. One with both mags read ends instead (rule 8).
    mutating func interrupt() -> Bool {
        recentCount = 0
        guard !isOver && closing == nil else { return false }
        if isReady { endWithoutBoth(); return false }
        var hadReading = lastBoth.isFinite      // a BOTH that is being read again was read before
        for v in rpm where v.isFinite { hadReading = true }
        lastBoth = .nan
        guard hadReading else { return false }
        for p in Position.allCases { forgetReading(p) }
        position = nil
        loss = nil
        unfinished = nil
        thrownOut = nil
        forgetVisit()
        assert(!isReady && !isComplete)
        return true
    }

    private mutating func forgetReading(_ p: Position) {
        rpm[p.rawValue] = .nan
        bothRPM[p.rawValue] = .nan
    }

    /// The engine has not been heard for a while: it stopped, or something is louder.
    var isUnheard: Bool { unheard >= MagCheckAssist.unheardWindows }

    /// The switch has been on a mag for `overdueWindows`, or the engine was not heard there for a while, and that mag is not read.
    /// The screen sends the switch back to BOTH then, and that stands until the next tap.
    var isOverdue: Bool { visit >= MagCheckAssist.overdueWindows && !hasReading && position != nil && position != .both }

    /// BOTH is read, and since then the engine was quiet, or RPM fell and came back. The pilot turns the switch first and then
    /// taps, so this can be a mag on which the engine quit before the tap.
    var mayHaveQuit: Bool { position == .both && hasReading && (hasBeenQuiet || (dipTo.isFinite && isRead)) }

    /// RPM read in a position; NaN until there is a reading.
    func rpm(_ p: Position) -> Double { rpm[p.rawValue] }

    /// Both mags are read, each against a BOTH.
    var isReady: Bool { bothRPM[1].isFinite && bothRPM[2].isFinite }

    /// Both mags are read, and BOTH after them, or it cannot come any more: time to compare them and `finish()`.
    var isComplete: Bool { closing != nil && !isOver }

    /// The run is over: nothing can be selected or recorded any more.
    mutating func finish() {
        guard isComplete else { return }
        assert(isReady)
        position = nil
        isOver = true
        forgetVisit()
        assert(!isComplete && !canSelect(.both))
    }

    // MARK: listening

    /// Where to look for the engine now: run-up power for the first BOTH, just below BOTH for a mag. A BOTH after a
    /// mag is where the one before it was, or the throttle moved, and then the pilot taps it once more. In the wide
    /// range 3/4 of its RPM fits the sound of some engines as well.
    func searchBand(redline: Double) -> ClosedRange<Double> {
        assert(redline.isFinite && redline > 0)
        let both = position != .both ? rpm[0] : (isInsisted ? .nan : lastBoth)
        let share = both.isFinite ? MagCheckAssist.magShare : runUp
        let whole = both.isFinite ? both : redline
        assert(whole > 0)
        return share.lowerBound * whole...share.upperBound * whole
    }

    /// Record one window for the selected position. `lowest` is the lowest RPM that can be a run-up on this
    /// engine. `frame`, when given, must already hold this window (`EngineAnalyzer.render`).
    mutating func record(_ r: EngineWindowResult, lowest: Double = 0, frame: EngineDisplayFrame? = nil) {
        guard let p = position, closing == nil else { return }
        visit = min(visit + 1, MagCheckAssist.overdueWindows)
        let usable = r.isMeasured && r.confidence >= EngineWindowState.minConfidence
        let isIdle = usable && isReady && isIdle(r)
        unheard = usable ? 0 : unheard + 1
        if isUnheard && p != .both { visit = MagCheckAssist.overdueWindows }
        if !usable && (p != .both || hasReading) && r.fireDB < runUpDB - MagCheckAssist.silentDB { hasBeenQuiet = true }
        if hasReading { sinceReading = min(sinceReading + 1, MagCheckAssist.refineWindows) }
        if isReady { checkTheEnd(usable ? r.rpm : .nan, isIdle)
        } else if p == .both && hasReading { checkIsHeard(usable ? r.rpm : .nan) }
        guard usable, !isIdle, position != nil, closing == nil else { return }
        let before = recentCount > 0 ? recentRPM[newest] : .nan
        push(r, r.clipped ? nil : frame)
        watch(p, before, r.rpm)
        guard isSteady, position != nil, closing == nil else { return }
        if rpm[0].isFinite ? !isPossible(mean) : mean < lowest {
            if isReady { return }           // rule 8 ends the run
            if !rpm[0].isFinite { wait = .tooLow } else if !isFinal { loseBothFar(p) }
        } else if p == .both { considerBoth(mean) } else { considerMag(p, mean) }
        assert(position != nil || loss != nil)
    }

    private mutating func push(_ r: EngineWindowResult, _ frame: EngineDisplayFrame?) {
        assert(r.isMeasured)
        newest = (newest + 1) % MagCheckAssist.steadyWindows
        recentCount = min(recentCount + 1, MagCheckAssist.steadyWindows)
        recentRPM[newest] = r.rpm
        recentConfidence[newest] = frame == nil ? 0 : r.confidence
        newestDB = r.fireDB
        newestBetweenDB = r.horDB
        for k in 0..<MagCheckAssist.slots {
            recentComb[newest * MagCheckAssist.slots + k] = frame?.lineDB[k] ?? .nan
            if let frame { combKinds[k] = frame.kinds[k] }
        }
        assert(newest < MagCheckAssist.steadyWindows && recentCount <= MagCheckAssist.steadyWindows)
    }

    private var isSteady: Bool {
        guard recentCount == MagCheckAssist.steadyWindows else { return false }
        var lo = recentRPM[0], hi = recentRPM[0]
        for v in recentRPM { lo = min(lo, v); hi = max(hi, v) }
        assert(lo.isFinite && hi >= lo)
        return hi - lo <= steadySpan
    }

    private var mean: Double {
        var sum = 0.0
        for v in recentRPM { sum += v }
        return sum / Double(MagCheckAssist.steadyWindows)
    }

    /// Rule 5.
    private var isFinal: Bool { position != .both && hasReading && sinceReading >= MagCheckAssist.refineWindows }

    // MARK: rules

    /// Rules 3 and 6: what RPM does between readings. Two windows in a row, so one odd window decides nothing.
    private mutating func watch(_ p: Position, _ before: Double, _ now: Double) {
        guard before.isFinite else { return }
        if abs(now - before) > steadySpan { wait = nil }      // something is being done about it
        guard rpm[0].isFinite else { return }
        let rise = min(before, now) - rpm[0], fall = rpm[0] - max(before, now)
        assert(rise <= 0 || fall <= 0)
        if p == .both {
            if rise > move { loseBoth(isUp: true)
            } else if fall > move { isRead = false; wait = .fell }
            if fall > max(move, nearBoth) { dipTo = min(dipTo, max(before, now)) }      // less can be a gust
        } else if !hasReading && !hasLeft {
            if min(before, now) - fallenTo > nearBoth { hasLeft = true }
            guard fall > nearBoth && isPossible(max(before, now)) else { return }
            fallenTo = min(fallenTo, max(before, now))
            // RPM that wanders around the line has not fallen late.
            if doubts > 0 && doubtSum / Double(doubts) - max(before, now) > steadySpan { isLate = true }
        }
    }

    /// A mag can bring RPM this low. Half of BOTH is a window that was misread, or the throttle.
    private func isPossible(_ onMag: Double) -> Bool { onMag >= MagCheckAssist.closedShare * rpm[0] }

    /// Rule 6: BOTH does not count for long without being heard.
    private mutating func checkIsHeard(_ now: Double) {
        assert(position == .both && hasReading && rpm[0].isFinite)
        let fits = now.isFinite && abs(now - rpm[0]) <= move
        sinceHeard = fits ? 0 : sinceHeard + 1
        if sinceHeard >= MagCheckAssist.bothLasts { loseBoth() }
    }

    /// Rule 8: with both mags read, only BOTH is missing. The windows need not follow each other, because an idle is
    /// misread now and then. One whose RPM is not known says nothing: somebody talks.
    private mutating func checkTheEnd(_ now: Double, _ isIdle: Bool) {
        assert(isReady && closing == nil)
        sinceMag += 1
        if now.isFinite && !isRunUp(now) { wasOff = true }
        if isIdle || (now.isFinite && !isRunUp(now)) { offSwitch += 1 }
        if offSwitch >= MagCheckAssist.doubtWindows || sinceMag >= MagCheckAssist.lastBothLasts { endWithoutBoth() }
    }

    /// The switch is somewhere, and the throttle about where it was.
    private func isRunUp(_ now: Double) -> Bool {
        guard let lastMag else { return false }
        let both = bothRPM[lastMag.rawValue], mag = rpm[lastMag.rawValue]
        assert(both.isFinite && mag.isFinite)
        return now >= mag - nearBoth && now <= MagCheckAssist.openedShare * both
    }

    /// Rule 8: the throttle was closed, whatever the RPM was read as. Sound that comes on top, like a voice, never makes the
    /// firing tones quieter.
    private func isIdle(_ r: EngineWindowResult) -> Bool {
        assert(isReady)
        return r.fireDB < runUpDB - MagCheckAssist.quieterDB && r.horDB > runUpBetweenDB + MagCheckAssist.idleDB
    }

    /// Rule 8: the result stands, and says that no BOTH confirmed it.
    private mutating func endWithoutBoth() {
        assert(isReady && closing == nil)
        closing = otherBoth.isFinite ? .differs(otherBoth.rounded()) : .notHeard
    }

    /// Rule 6: the mags cannot be compared with this BOTH any more. A mag that is read already has its own. `isUp`: RPM is higher. When
    /// the engine fires as loud as on BOTH, that is the throttle, and tones that were quiet for a moment were only moving. When it does
    /// not, twice the RPM of an engine that is stopping was heard.
    private mutating func loseBoth(isUp: Bool = false) {
        assert(rpm[0].isFinite)
        if isReady { endWithoutBoth(); return }
        let isThrottle = isUp && newestDB > runUpDB - MagCheckAssist.silentDB
        loss = isThrottle ? .changed : hasBeenQuiet ? .fellFar : isUnheard ? .notHeard : .changed
        leave(for: nil)
        forgetReading(.both)
        position = nil
        forgetVisit()
        assert(!canSelect(.left) && !canSelect(.right))
    }

    /// The same, because RPM is lower than any mag brings it.
    private mutating func loseBothFar(_ p: Position) {
        assert(!isReady && rpm[0].isFinite)
        if p != .both && !hasReading { forgetReading(p) }       // from an earlier visit: the engine hardly runs on it now
        loseBoth()
        guard p != .both else { return }
        loss = .fellFar
        unfinished = p
    }

    /// The recent windows agree on `mean` while the switch should be on BOTH.
    private mutating func considerBoth(_ mean: Double) {
        assert(position == .both && mean.isFinite)
        if hasReading && mean < rpm[0] - steadySpan {        // rule 6: a step, not drift
            isRead = false
            wait = .fell
            doubts += 1
            if doubts >= MagCheckAssist.bothLasts { loseBoth() }
            return
        }
        if !hasReading && !isBack(mean, to: lastBoth) {        // rule 4
            if isReady && !isRunUp(mean) { return }     // the check is over for the pilot: rule 8 ends the run
            doubts += 1
            guard isInsisted || doubts > MagCheckAssist.strangeWindows else { return }
            otherBoth = mean
            guard isInsisted else { wait = .notBack; return }
        }
        if !hasReading && otherBoth.isFinite, let lastMag { thrownOut = lastMag; forgetReading(lastMag) }
        lastBoth = .nan
        take(.both, mean)
        if isReady { closing = .back }
    }

    /// Rule 4: is this the RPM of the BOTH `before` the last mag? It can be lower by half of that mag's drop at
    /// most, or the mag's own RPM would pass for BOTH.
    private func isBack(_ mean: Double, to before: Double) -> Bool {
        guard before.isFinite, let lastMag else { return true }
        assert(mean.isFinite)
        let drop = before.rounded() - rpm[lastMag.rawValue].rounded()      // as `Summary` has it
        let hasDrop = drop >= minDrop       // false too when that mag was not read
        return mean - before <= nearBoth && before - mean <= (hasDrop ? min(nearBoth, drop / 2) : nearBoth)
    }

    /// The recent windows agree on `mean` while the switch should be on this mag.
    private mutating func considerMag(_ p: Position, _ mean: Double) {
        assert(p != .both && rpm[0].isFinite)
        if hasReading && isDoubtful { return }
        if isFinal {
            // Rule 8. A mag can wander by `move`, so a small drop needs the tap. So does an RPM that was lower first.
            let rise = mean - rpm[p.rawValue], drop = rpm[0] - rpm[p.rawValue]
            let isUp = !wasOff && rise > max(move, MagCheckAssist.backShare * drop)
            if isReady && isUp && isBack(mean, to: rpm[0]) { closing = .back }
            return
        }
        if mean > rpm[0] + nearBoth { loseBoth(isUp: true); return }        // rule 6
        let likeBoth = mean > rpm[0] - nearBoth
        if likeBoth && hasReading { throwOut(p) }        // refined, it is BOTH after all
        if !hasReading && !isBelieved(mean, likeBoth) { return }
        assert(!isDoubtful || doubts > MagCheckAssist.doubtWindows)
        // In gusts a live mag can look like a small drop for seconds, so it takes all that was heard.
        take(p, isDoubtful ? doubtSum / Double(doubts) : mean)
    }

    /// Rule 3, for the first reading of a visit.
    private mutating func isBelieved(_ mean: Double, _ likeBoth: Bool) -> Bool {
        assert(!hasReading && position != .both)
        // Only the RPM that it left is this mag. Lower than that is the throttle closing.
        if hasLeft && abs(mean - fallenTo) > nearBoth {
            if !isOverdue { askForTap(.leftEarly) }     // else the screen has asked for BOTH by now
            return false
        }
        guard likeBoth else {
            if isLate { askForTap(.fellLate); return false }
            guard isCrossed else { return true }
            wait = .crossed
            crossed += 1
            return crossed > MagCheckAssist.doubtWindows
        }
        if mean - dipTo > MagCheckAssist.returnShare * nearBoth { hasBeenQuiet = true }     // it fell before the tap, and is back: the same
        if hasBeenQuiet { askForTap(.leftEarly); return false }     // BOTH again, or the engine would still be quiet
        if isOverdue { return false }                               // BOTH again, as the screen asked
        askForTap(.noDrop)
        // The switch was turned only now, to a mag with a small drop: what was heard before is not this mag.
        if doubts > 0 && doubtSum / Double(doubts) - mean > minDrop { doubts = 0; doubtSum = 0 }
        doubts += 1
        doubtSum += mean
        isDoubtful = doubts > MagCheckAssist.doubtWindows
        return isDoubtful
    }

    /// Only the pilot knows where the switch is.
    private mutating func askForTap(_ why: Wait) {
        assert(position != .both && !hasReading)
        wait = why
        isTapAsked = true
    }

    /// Only a reading from this visit can be thrown out.
    private mutating func throwOut(_ p: Position) {
        assert(p != .both && hasReading)
        forgetReading(p)
        hasReading = false
        isRead = false
        sinceReading = 0
        doubtSum = 0
        assert(!isComplete)
    }

    private mutating func take(_ p: Position, _ mean: Double) {
        assert(mean.isFinite)
        let i = p.rawValue, slots = MagCheckAssist.slots
        rpm[i] = mean
        runUpDB = p == .both ? newestDB : min(runUpDB, newestDB)
        runUpBetweenDB = p == .both ? newestBetweenDB : max(runUpBetweenDB, newestBetweenDB)
        for k in 0..<slots { combDB[i * slots + k] = recentLine(k) }
        if p != .both {     // rule 2
            lastMag = p
            thrownOut = nil
            otherBoth = .nan        // it was about the BOTH before this mag, and `closing` is about the one after it
            sinceMag = 0
            offSwitch = 0
            wasOff = false
            bothRPM[i] = rpm[0]
            if unfinished == p || isReady { unfinished = nil }
            for k in 0..<slots { combDB[MagCheckAssist.reference(p) * slots + k] = combDB[k] }
        }
        hasReading = true
        isRead = true
        wait = nil
        doubts = 0
        assert(rpm[0].isFinite)
    }

    /// Power mean of one comb line over the recent windows that are clear (`clearShare`), dB; NaN when it was
    /// never in band.
    private func recentLine(_ k: Int) -> Double {
        assert(k >= 0 && k < MagCheckAssist.slots)
        var best = 0.0
        for c in recentConfidence { best = max(best, c) }
        guard best > 0 else { return .nan }         // every window was too loud
        assert(best >= EngineWindowState.minConfidence, "only windows that can be trusted are kept")
        var sum = 0.0, n = 0
        for w in 0..<MagCheckAssist.steadyWindows where recentConfidence[w] >= MagCheckAssist.clearShare * best {
            let db = recentComb[w * MagCheckAssist.slots + k]
            if db.isFinite { sum += pow(10, db / 10); n += 1 }
        }
        return n > 0 ? 10 * log10(sum / Double(n)) : .nan
    }

    // MARK: result

    /// Where `combDB` keeps the BOTH that a mag is compared with.
    private static func reference(_ mag: Position) -> Int {
        assert(mag != .both)
        return mag.rawValue + 2
    }

    /// How far a mag's between-firing tones stand above the same tones on BOTH (or above `faintDB`), and on the
    /// other mag too when `overOther`, dB: the mean of the three that rise most, up to order 4. NaN with
    /// fewer than three. In tenths, as the screen shows it, so the verdict follows from its numbers.
    ///
    /// The three that rise most, because a missing cylinder lifts some tones and can cancel others.
    /// Above the other mag too, because the RPM drop alone moves tones onto cabin resonances, and both
    /// mags drop.
    private func roughness(_ p: Position, overOther: Bool) -> Double {
        assert(p != .both)
        let mine = p.rawValue * MagCheckAssist.slots
        let other = (p == .left ? Position.right : .left).rawValue * MagCheckAssist.slots
        let both = MagCheckAssist.reference(p) * MagCheckAssist.slots
        var first = -Double.infinity, second = -Double.infinity, third = -Double.infinity
        for k in 0..<MagCheckAssist.roughSlots where combKinds[k] == .between {
            let level = combDB[mine + k], onBoth = combDB[both + k], onOther = combDB[other + k]
            guard level.isFinite, onBoth.isFinite, onOther.isFinite else { continue }
            let rise = level - max(onBoth, overOther ? onOther : MagCheckAssist.faintDB, MagCheckAssist.faintDB)
            if rise > first { third = second; second = first; first = rise
            } else if rise > second { third = second; second = rise
            } else if rise > third { third = rise }
        }
        assert(first >= second && second >= third)
        return third.isFinite ? ((first + second + third) / 3 * 10).rounded() / 10 : .nan
    }

    /// `roughness` of both mags. NaN for both when either cannot be compared, so that one that was too loud
    /// never makes the other one look like the only rough one.
    private func rises(overOther: Bool) -> (left: Double, right: Double) {
        let left = roughness(.left, overOther: overOther), right = roughness(.right, overOther: overOther)
        guard left.isFinite && right.isFinite else { return (.nan, .nan) }
        assert(isReady)
        return (left, right)
    }

    /// Each mag is rougher than BOTH, and neither is rougher than the other. With a different cylinder fouled on
    /// each mag, one can still stand out against the other, and then only that one is named (1 in 20 in
    /// simulated cabins). Naming both there would blame a healthy mag about as often.
    private var isBothRougher: Bool {
        let one = rises(overOther: true), each = rises(overOther: false)
        guard max(one.left, one.right) <= MagCheckAssist.roughnessRiseDB else { return false }
        return min(each.left, each.right) > MagCheckAssist.bothRiseDB
    }

    /// The three combs; nil until `isReady`. BOTH is the power mean of the two that the mags are compared with.
    /// Builds new arrays: call once per run-up (with `summary()`), not per window.
    func comb() -> Comb? {
        guard isReady else { return nil }
        let slots = MagCheckAssist.slots
        var lines = [[Double]](repeating: [Double](repeating: .nan, count: slots), count: 3)  // p10: alloc-ok once per run-up
        var references = lines
        for k in 0..<slots {
            for p in [Position.left, .right] {
                lines[p.rawValue][k] = combDB[p.rawValue * slots + k]
                references[p.rawValue][k] = combDB[MagCheckAssist.reference(p) * slots + k]
            }
            lines[0][k] = 10 * log10((pow(10, references[1][k] / 10) + pow(10, references[2][k] / 10)) / 2)
            references[0][k] = lines[0][k]
        }
        assert(lines.count == 3 && references.count == 3)
        let isBoth = isBothRougher, rise = rises(overOther: !isBoth)
        return Comb(kinds: combKinds, lineDB: lines, referenceDB: references, riseDB: [.nan, rise.left, rise.right],
                    isBothRougher: isBoth)
    }

    /// nil until `isComplete`. In whole RPM, as the screen shows them, so its numbers add up and the verdict
    /// follows from them.
    func summary() -> Summary? {
        guard isReady, let closing, let lastMag else { return nil }
        let left = MagReading(both: bothRPM[1].rounded(), rpm: rpm[1].rounded())
        let right = MagReading(both: bothRPM[2].rounded(), rpm: rpm[2].rounded())
        let difference = abs(left.drop - right.drop)
        var findings: [Finding] = [], hasMoved = false
        if case .differs = closing { hasMoved = true }      // the last mag's drop does not count, so it is no finding either
        if !(hasMoved && lastMag == .left) { appendDropFindings(left.drop, .left, &findings) }
        if !(hasMoved && lastMag == .right) { appendDropFindings(right.drop, .right, &findings) }
        if let limits, !hasMoved, difference > limits.maxDifferenceRPM { findings.append(.differenceExceeds(differenceRPM: difference)) }  // p10: alloc-ok once per run-up, not per window
        if MagCheckAssist.comparesSound(engine) { appendRoughFindings(&findings) }
        assert(findings.count <= 5)
        return Summary(left: left, right: right, last: lastMag, closing: closing, limits: limits, findings: findings, engine: engine)
    }

    private func appendDropFindings(_ drop: Double, _ p: Position, _ out: inout [Finding]) {
        if let limits, drop > limits.maxDropRPM { out.append(.dropExceeds(p, dropRPM: drop)) }  // p10: alloc-ok once per run-up, not per window
        if drop < minDrop && MagCheckAssist.judgesNoDrop(engine) { out.append(.noDrop(p)) }  // p10: alloc-ok once per run-up, not per window
    }

    private func appendRoughFindings(_ out: inout [Finding]) {
        assert(isReady)
        if isBothRougher {
            let each = rises(overOther: false)
            out.append(.bothRougher(riseDB: min(each.left, each.right)))  // p10: alloc-ok once per run-up, not per window
            return
        }
        let one = rises(overOther: true)
        if one.left > MagCheckAssist.roughnessRiseDB { out.append(.rougherOn(.left, riseDB: one.left)) }  // p10: alloc-ok once per run-up, not per window
        if one.right > MagCheckAssist.roughnessRiseDB { out.append(.rougherOn(.right, riseDB: one.right)) }  // p10: alloc-ok once per run-up, not per window
    }
}
