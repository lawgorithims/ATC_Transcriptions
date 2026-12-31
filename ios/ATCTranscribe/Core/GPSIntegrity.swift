import Foundation

/// How much the position solution can be trusted right now, worst-first when several apply.
///
/// ⚠️ NO FEATURE MAY SWITCH ITSELF OFF ON THIS. It says how to MARK a position: the colour of the symbol, the
/// words in the GPS bar, whether a glidepath may be called "on path". While a fix arrives the app uses it. A
/// pilot reported the alternative from the air: the signal got bad, and the app stopped using GPS.
///
/// This is a KINEMATIC integrity check, not a signal-level one. iOS exposes no DOP, no satellite count,
/// no per-satellite SNR and no raw GNSS measurements (that is Android's `GnssMeasurement` API), so a
/// receiver-autonomous check on pseudoranges is impossible here. What CoreLocation *does* give is an
/// accuracy estimate plus an independently-computed velocity, and a spoofed or degraded solution shows
/// up in the disagreement between them — a position that teleports while ground speed stays smooth, an
/// implied speed no aircraft can fly, an accuracy that explodes. Those are the tells we can actually see.
enum GPSIntegrityState: Int, Comparable, Sendable {
    case unknown = 0      // no fix yet this session — show nothing
    case nominal = 1      // accuracy fine, kinematics self-consistent
    case degraded = 2     // coarse, slightly late, or one odd reading
    case unreliable = 3   // very coarse, or no fix for half a minute
    case suspect = 4      // the position stepped away and stayed away, or software is making it

    static func < (a: GPSIntegrityState, b: GPSIntegrityState) -> Bool { a.rawValue < b.rawValue }
}

/// Why the monitor is in its current state. Several can hold at once; the state is the worst of them.
enum GPSIntegrityReason: String, Sendable, CaseIterable {
    case accuracyDegraded        // horizontal accuracy past the caution threshold
    case accuracyUnusable        // horizontal accuracy past the usable threshold
    case fixStale                // no fresh fix — the observable consequence of jamming or a lost lock
    case positionJump            // position moved much further than the reported velocity allows
    case impossibleSpeed         // implied ground speed beyond the aircraft envelope
    case impossibleAcceleration  // reported speed changed faster than an airframe can
    case simulatedSource         // the OS flags this location as software-generated

    /// Short cockpit-readable phrase for the banner / log.
    var label: String {
        switch self {
        case .accuracyDegraded:       return "accuracy degraded"
        case .accuracyUnusable:       return "accuracy unusable"
        case .fixStale:               return "fix stale"
        case .positionJump:           return "position jump"
        case .impossibleSpeed:        return "impossible speed"
        case .impossibleAcceleration: return "impossible acceleration"
        case .simulatedSource:        return "simulated location"
        }
    }
}

/// The monitor's output: the state, why, and the derived quantities consumers need to decide what to
/// draw and what to suppress. Pure value type — snapshot it, publish it, log it.
struct GPSIntegrityAssessment: Equatable, Sendable {
    var state: GPSIntegrityState = .unknown
    var reasons: [GPSIntegrityReason] = []
    var at: Date = .distantPast

    /// 1-sigma horizontal radius of the last fix, in metres — the accuracy ring's radius.
    var horizontalAccuracyM: Double?
    /// True when the reported course is trustworthy: computed, inside its 1-sigma limit, and the
    /// aircraft is moving fast enough that GPS course isn't just noise. Gate wind-correction and any
    /// track-up rotation on this.
    var courseUsable = false
    /// True when the reported ground speed is trustworthy (inside its 1-sigma limit).
    var speedUsable = false
    /// Derived vertical speed in feet per minute over the smoothing baseline — a GPS VSI for a device
    /// with no baro. nil until two fixes span the baseline with usable altitudes.
    var verticalSpeedFpm: Double?

    /// This fix is far from where the flight path says, and nothing yet shows which of the two is right. The
    /// map still draws it. The flight recorder waits, so one wild reading is not logged as ten miles flown.
    var isJumpUnproven = false
    /// Moving, as far as the fixes can tell, also when they carry no speed. nil: nothing has said.
    var isMoving: Bool?
    /// How far the position stepped away, in metres, once that is confirmed and until it comes back.
    var displacedM: Double?
    /// The position leapt to a place where it stands still. Its speed and height may not say the flight is over.
    var isFalseRest = false
    /// The fix is coarse because Precise Location is off, not because of the signal.
    var isApproximate = false

    /// This verdict was PINNED by `--force-gps-integrity`, not measured. Always false in a release
    /// build, because the only thing that can set it does not exist in one.
    ///
    /// It is carried on the assessment rather than kept beside it so that every consumer sees it — the
    /// banner says "forced" on its face. A test affordance that looks exactly like the real thing is
    /// one a pilot can leave armed by accident, and this one's whole purpose is to make the app behave
    /// as though the GPS were failing.
    var isSimulatedVerdict = false

    // MARK: How to mark this fix
    //
    // ⚠️ THERE USED TO BE GATES HERE, AND EACH ONE COST THE PILOT SOMETHING IN THE AIR. The first deleted the
    // airplane from the map when the signal dipped. The next, for a "suspect" fix, took away the present
    // position, AGL and Direct-To for a minute after a single odd pair of readings. They are gone. What is
    // left says how a position is drawn and worded, never whether it is used.

    /// Good enough to call an airplane "on path" on a glidepath. Anything less is still shown, marked as poor
    /// GPS and in no colour that means "on path".
    var isTrustedForGuidance: Bool { state < .degraded && !isFixStale }

    /// The aircraft was moving and its fixes stopped. A parked aircraft is not stale, however long it sits.
    var isFixStale: Bool { reasons.contains(.fixStale) }

    /// One-line reason phrase, worst-first, for the banner and the log ("position jump · accuracy degraded").
    var reasonText: String { reasons.map(\.label).joined(separator: " · ") }
}

/// One state TRANSITION, kept so a post-flight review can find the unreliable segments of a track.
struct GPSIntegrityEvent: Equatable, Sendable {
    var at: Date
    var from: GPSIntegrityState
    var to: GPSIntegrityState
    var reasons: [GPSIntegrityReason]
}

extension GPSLogStamp {
    /// Project an assessment (+ the fix it came from) into the JSONL log column. Returns nil in the
    /// `unknown` state so a run with no GPS feed logs no GPS field at all rather than a row of nils.
    /// Position is written whenever a fix arrived, which is also when the app plots it as current — the log
    /// and the map must agree about what happened. The state and reasons are logged beside it, so a
    /// coarse or doubtful position is recorded AS that rather than silently dropped; a post-flight review
    /// can then see both where the aircraft was and how much to believe it, which a gap cannot show.
    init?(assessment a: GPSIntegrityAssessment, fix: DeviceFix?) {
        guard a.state != .unknown else { return nil }
        self.init(state: String(describing: a.state),
                  reasons: a.reasons.isEmpty ? nil : a.reasons.map(\.rawValue),
                  accuracyM: a.horizontalAccuracyM,
                  lat: fix?.coord.lat, lon: fix?.coord.lon,
                  altFt: fix?.altitudeMSLft, vsFpm: a.verticalSpeedFpm,
                  courseUsable: a.courseUsable, speedUsable: a.speedUsable)
    }
}

/// Rolling GPS integrity check over a bounded window of recent fixes.
///
/// NASA/JPL Power-of-10: the fix history and the event log are fixed-capacity ring buffers (no unbounded
/// growth), every loop is bounded by those caps, there is no recursion, and `now` is injected rather
/// than read from the clock so every detector is deterministic under test.
///
/// Not thread-safe by design — `AppModel` owns one on the main actor and feeds it from the location
/// delegate, which already delivers on the main thread.
final class GPSIntegrityMonitor {

    /// Thresholds. Defaults are tuned for GA IFR: 30 m caution is roughly where a GPS position stops
    /// being good enough to fly an approach off, 100 m is unusable at any phase of flight.
    struct Config: Equatable, Sendable {
        var degradedAccuracyM = 30.0
        var unusableAccuracyM = 100.0
        var staleWarnS = 10.0
        var staleUnusableS = 30.0
        /// Staleness is only meaningful while MOVING. A parked receiver can legitimately deliver nothing
        /// for minutes — flagging that as a lost fix would cry wolf on every ramp. Below this ground speed the staleness
        /// detector stays silent (the tradeoff: a jam is not detected while stopped, when it matters least).
        var staleMotionMps = 2.5
        /// With no speed ever given, nobody can say it is parked: an iPad without GPS gets one Wi-Fi position on
        /// the ramp and none in the air. Past this its age is shown.
        var staleUnknownS = 300.0
        /// Envelope ceiling for the implied-speed check — generous so a fast turbine never trips it.
        var maxGroundSpeedKt = 700.0
        /// Two speeds a second apart differ by half a g in any poor signal. This is more than an airplane pulls
        /// along its own path, and it is asked only of speeds the receiver vouches for.
        var maxAccelG = 1.5
        /// A jump must exceed reported-velocity travel × this, plus both accuracy radii, plus slack.
        var jumpSpeedFactor = 3.0
        var jumpToleranceM = 75.0
        var courseAccuracyLimitDeg = 20.0
        var speedAccuracyLimitMps = 2.5
        /// Below this ground speed GPS course is noise (taxi, run-up) — course is reported unusable.
        var courseValidSpeedMps = 1.5
        /// One odd pair of readings marks the fix as doubtful for this long, so the colour does not flicker.
        /// It never reaches `.suspect` by itself: see `GPSDisplacement`.
        var doubtHoldS = 10.0
        /// iOS says software made the fix. Believed once it has said so for this long.
        var simulatedForS = 10.0
        /// ⚠️ HOW MANY CONSECUTIVE BAD OBSERVATIONS IT TAKES TO CALL A FIX UNUSABLE. One is not enough
        /// and never was: CoreLocation routinely emits a single fix with a blown accuracy estimate as
        /// the receiver re-acquires — under a wing in a steep turn, through a windscreen heater, on a
        /// handover between constellations — and the next fix is fine. Reporting the worst state on
        /// the strength of one reading is what made this monitor cry wolf in flight.
        ///
        /// Until the count is met the verdict is held at `.degraded`, so the pilot is still TOLD the
        /// signal is poor; what they are not told is that it is unusable, on evidence of one sample.
        /// Escalation only — clearing is immediate, because a receiver that has recovered should not
        /// have to prove it three times.
        var confirmUnreliableCount = 3
        /// Pairwise checks are skipped across gaps longer than this — a backgrounded app resuming is a
        /// gap, not a teleport, and must never be reported as one.
        var maxPairGapS = 30.0
        /// Minimum span between the two fixes used for the derived VSI.
        var vsBaselineS = 3.0
    }

    static let maxHistory = 32
    static let maxEvents = 64

    let config: Config
    private(set) var assessment = GPSIntegrityAssessment()
    private(set) var events: [GPSIntegrityEvent] = []
    private var history: [DeviceFix] = []
    private var doubtUntil: Date?
    /// What raised the doubt, so the held mark keeps naming the real cause.
    private var doubtReasons: [GPSIntegrityReason] = []
    private var displacement = GPSDisplacement()
    private var jumpHold = GPSJumpHold()
    private var motion = GPSMotion()
    private var velocity: GPSVelocity?
    private var simulatedSince: Date?
    /// Consecutive observations that wanted `.unreliable` — see `Config.confirmUnreliableCount`.
    private var unreliableRun = 0
    init(config: Config = .init()) {
        self.config = config
        history.reserveCapacity(Self.maxHistory)
    }

    var lastFix: DeviceFix? { history.last }

    /// Fold one fix in and return the new assessment. Out-of-order fixes (CoreLocation can replay a
    /// cached location) are dropped rather than treated as a jump.
    @discardableResult
    func ingest(_ fix: DeviceFix) -> GPSIntegrityAssessment {
        assert(fix.horizontalAccuracyM >= 0, "an invalid fix must not reach the monitor")
        assert(history.count <= Self.maxHistory, "history exceeded its cap")
        if let prev = history.last, fix.timestamp <= prev.timestamp { return assessment }

        var reasons = accuracyReasons(fix)
        if fix.isSimulated { reasons.append(.simulatedSource) }
        simulatedSince = fix.isSimulated ? (simulatedSince ?? fix.timestamp) : nil
        let odd = history.last.map { pairReasons(prev: $0, fix: fix) } ?? []
        reasons.append(contentsOf: odd)
        let jumped = odd.contains(.positionJump) || odd.contains(.impossibleSpeed)
        displacement.note(prev: history.last, fix: fix, jumped: jumped, odd: !odd.isEmpty, before: velocity)
        jumpHold.note(prev: history.last, fix: fix, jumped: jumped, before: velocity)
        motion.note(fix, movingMps: config.staleMotionMps)
        noteVelocity(fix)
        if !odd.isEmpty {
            doubtUntil = fix.timestamp.addingTimeInterval(config.doubtHoldS)
            doubtReasons = odd
        }

        history.append(fix)
        if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }

        return apply(reasons: reasons, now: fix.timestamp, accuracy: fix.horizontalAccuracyM, fix: fix)
    }

    /// What the next fix is measured against. A standing aircraft has no course, and needs none.
    private func noteVelocity(_ fix: DeviceFix) {
        guard let mps = fix.groundSpeedMps, mps.isFinite else { return }
        if mps < config.staleMotionMps {
            velocity = GPSVelocity(mps: 0, courseDeg: 0, at: fix.timestamp)
        } else if let course = fix.courseDeg, course.isFinite {
            velocity = GPSVelocity(mps: mps, courseDeg: course, at: fix.timestamp)
        }
    }

    /// Re-evaluate WITHOUT a new fix — this is what catches a fix that simply stops arriving, which is
    /// how jamming and a lost lock actually present to an iOS app. Call it on a timer.
    ///
    /// Staleness is gated on MOTION: a stationary receiver may legitimately deliver nothing for minutes
    /// (an iPad without GPS does), and reporting that as a lost fix would fire on every ramp. Only a fix
    /// that was MOVING and then went quiet is evidence of anything. A last fix with no speed in it does not
    /// say it had stopped: `GPSMotion` remembers.
    @discardableResult
    func tick(now: Date) -> GPSIntegrityAssessment {
        guard let last = history.last else {
            assessment.at = now                    // still nothing, as of now
            return assessment
        }
        let age = now.timeIntervalSince(last.timestamp)
        assert(age.isFinite, "fix age must be finite")
        assert(config.staleMotionMps >= 0, "motion gate must be non-negative")
        var reasons = accuracyReasons(last)
        if last.isSimulated { reasons.append(.simulatedSource) }
        let limit = motion.isMoving.map { $0 ? config.staleWarnS : .infinity } ?? config.staleUnknownS
        if age >= limit { reasons.append(.fixStale) }
        return apply(reasons: reasons, now: now, accuracy: last.horizontalAccuracyM, fix: last,
                     staleAge: age)
    }

    /// Forget everything (source change, session restart). Events are cleared too.
    func reset() {
        history.removeAll(keepingCapacity: true)
        events.removeAll(keepingCapacity: true)
        doubtUntil = nil
        doubtReasons = []
        displacement = GPSDisplacement()
        jumpHold = GPSJumpHold()
        motion = GPSMotion()
        velocity = nil
        simulatedSince = nil
        unreliableRun = 0
        assessment = GPSIntegrityAssessment()
    }

    /// The flight in which the position stepped away is over, or the pilot says the position is right.
    func forgetDisplacement() { displacement = GPSDisplacement() }

    /// The feed was stopped with a position on screen. Whatever comes next is compared with nothing, and until
    /// it comes the position kept is an old one.
    @discardableResult
    func pause(now: Date) -> GPSIntegrityAssessment {
        let accuracy = history.last?.horizontalAccuracyM
        let wasMoving = motion.isMoving
        var displaced = displacement
        displaced.interrupt()
        reset()
        displacement = displaced                   // a glance at another app does not make a false position good
        assessment = GPSIntegrityAssessment(state: .unreliable, reasons: [.fixStale], at: now,
                                            horizontalAccuracyM: accuracy)
        assessment.isMoving = wasMoving
        return assessment
    }

    // MARK: - Detectors

    /// Accuracy thresholds — the cheapest and most reliable signal iOS gives us.
    private func accuracyReasons(_ fix: DeviceFix) -> [GPSIntegrityReason] {
        if fix.horizontalAccuracyM > config.unusableAccuracyM { return [.accuracyUnusable] }
        if fix.horizontalAccuracyM > config.degradedAccuracyM { return [.accuracyDegraded] }
        return []
    }

    /// Consistency between two consecutive fixes: does the distance travelled agree with the velocity
    /// the receiver independently reported, and is the motion physically possible?
    private func pairReasons(prev: DeviceFix, fix: DeviceFix) -> [GPSIntegrityReason] {
        let dt = fix.timestamp.timeIntervalSince(prev.timestamp)
        guard dt > 0, dt <= config.maxPairGapS else { return [] }   // a resume gap is not a teleport
        let metres = Geo.nmBetween(prev.coord, fix.coord) * 1852.0
        assert(metres >= 0, "distance must be non-negative")
        var out: [GPSIntegrityReason] = []

        // Less both accuracy radii: a fix good to a mile, then one good to 5 m, moves the symbol a mile
        // in a second without anything having moved.
        let atLeast = max(metres - prev.horizontalAccuracyM - fix.horizontalAccuracyM, 0)
        if (atLeast / dt) * 1.943844492 > config.maxGroundSpeedKt { out.append(.impossibleSpeed) }

        // The position moved and the velocity did not. Both accuracy radii are taken off, so ordinary noise
        // at the edge of a poor fix never trips it. On its own it means one odd reading, no more.
        if let reported = fix.groundSpeedMps ?? prev.groundSpeedMps {
            let allowed = reported * dt * config.jumpSpeedFactor
                + prev.horizontalAccuracyM + fix.horizontalAccuracyM + config.jumpToleranceM
            if metres > allowed { out.append(.positionJump) }
        }

        if let a = prev.groundSpeedMps, let b = fix.groundSpeedMps, speedVouchedFor(prev), speedVouchedFor(fix),
           abs(b - a) / dt > config.maxAccelG * 9.80665 {
            out.append(.impossibleAcceleration)
        }
        return out
    }

    /// Vertical speed in fpm from the newest fix back to the most recent one at least `vsBaselineS`
    /// older — differencing adjacent 1 Hz fixes would be pure noise. Bounded reverse scan (rule 2).
    private func verticalSpeedFpm() -> Double? {
        guard let newest = history.last, let newAlt = newest.altitudeMSLm else { return nil }
        assert(history.count <= Self.maxHistory, "history exceeded its cap")
        for i in stride(from: history.count - 2, through: 0, by: -1) {
            let older = history[i]
            guard let oldAlt = older.altitudeMSLm else { continue }
            let dt = newest.timestamp.timeIntervalSince(older.timestamp)
            if dt >= config.vsBaselineS {
                return (newAlt - oldAlt) * 3.280839895 / (dt / 60.0)
            }
        }
        return nil
    }

    // MARK: - State

    /// Map reasons to a state, hold a short doubt, publish, and record a transition event.
    private func apply(reasons: [GPSIntegrityReason], now: Date, accuracy: Double,
                       fix: DeviceFix, staleAge: TimeInterval = 0) -> GPSIntegrityAssessment {
        var state = reasons.reduce(GPSIntegrityState.nominal) { max($0, Self.severity(of: $1, staleAge: staleAge, config: config)) }
        var reasons = reasons

        // Confirmation before condemnation. A lone fix that wants `.unreliable` is held at `.degraded`
        // until `confirmUnreliableCount` of them agree — see that field for why one is not evidence.
        // Counted, not timed, so it behaves the same at any fix rate. Age is exempt: it is measured, not
        // a noisy reading, and waiting for three more ticks only kept a dead fix usable for longer.
        // So is an approximate fix: iOS blurred it, and the next one will be just as coarse.
        if (reasons.contains(.fixStale) && staleAge >= config.staleUnusableS)
            || (fix.isApproximate && state == .unreliable) {
            unreliableRun = config.confirmUnreliableCount
        } else if state == .unreliable {
            unreliableRun = min(unreliableRun + 1, config.confirmUnreliableCount)
            if unreliableRun < config.confirmUnreliableCount { state = .degraded }
        } else {
            unreliableRun = 0                      // recovered, or never started — clearing is immediate
        }
        assert(unreliableRun <= config.confirmUnreliableCount, "confirmation run exceeded its cap")

        // One odd pair of readings is ordinary in a poor signal: a mark for a few seconds, no more.
        if let until = doubtUntil, now < until {
            state = max(state, .degraded)
            reasons.append(contentsOf: doubtReasons.filter { !reasons.contains($0) })
        }
        // It stepped, and half a minute will tell. Until then it is not called good.
        if displacement.isWatching {
            state = max(state, .degraded)
            if !reasons.contains(.positionJump) { reasons.append(.positionJump) }
        }
        let displaced = displacement.isConfirmed(at: now)
        let simulated = simulatedSince.map { now.timeIntervalSince($0) >= config.simulatedForS } ?? false
        if displaced || simulated {
            state = .suspect
            if displaced, !reasons.contains(.positionJump) { reasons.append(.positionJump) }
        } else if displacement.isUnresolved {
            // Minutes have passed and it has not come back. Nothing says it is right, so it is never "good" again
            // until it does: amber, and in no colour that means "on path".
            state = max(state, .degraded)
            if !reasons.contains(.positionJump) { reasons.append(.positionJump) }
        }

        let ordered = Self.ordered(reasons, staleAge: staleAge, config: config)
        var next = GPSIntegrityAssessment(state: state, reasons: ordered, at: now,
                                          horizontalAccuracyM: accuracy)
        next.isJumpUnproven = jumpHold.isHolding || displacement.isWatching
        next.isMoving = motion.isMoving
        next.displacedM = displacement.displacedM
        next.isFalseRest = displacement.isFalseRest
        next.isApproximate = fix.isApproximate
        // Speed, course and climb go by their own accuracy, not by the state: a wide position fix often comes
        // with a good speed. They stop only when the fixes do, because then they are about the past.
        let stopped = reasons.contains(.fixStale)
        next.courseUsable = !stopped && courseUsable(fix)
        next.speedUsable = !stopped && speedUsable(fix)
        next.verticalSpeedFpm = stopped ? nil : verticalSpeedFpm()

        if next.state != assessment.state {
            events.append(GPSIntegrityEvent(at: now, from: assessment.state, to: next.state,
                                            reasons: ordered))
            if events.count > Self.maxEvents { events.removeFirst(events.count - Self.maxEvents) }
        }
        assessment = next
        return next
    }

    #if DEBUG
    /// Rewrite a live assessment as the pinned state, keeping the fields that still make sense.
    ///
    /// The accuracy is WIDENED to something each state would plausibly carry, because the point of
    /// forcing a state is to see what it looks like, and the 1-sigma ring drawn from a real 5 m fix is
    /// smaller than the ownship symbol sitting on it. `.suspect` keeps the real figure: a spoofed fix
    /// characteristically reports excellent accuracy, and that is part of what it looks like.
    ///
    /// Applied by `DeviceLocation` at the point every verdict is published — not inside `apply`,
    /// because the flight-simulator path builds its own assessment and never reaches the detectors,
    /// and a flag that could not be used with `--hold-ownship` could not be used at all: a held
    /// ownship is the only way to put a steady airplane on the map in the Simulator.
    ///
    /// Pure and `static` so a test can ask what forcing produces without driving a monitor.
    static func forcing(_ a: GPSIntegrityAssessment, to state: GPSIntegrityState) -> GPSIntegrityAssessment {
        var out = a
        out.state = state
        out.isSimulatedVerdict = true
        switch state {
        case .degraded:
            out.reasons = [.accuracyDegraded]
            out.horizontalAccuracyM = max(a.horizontalAccuracyM ?? 0, 45)
        case .unreliable:
            out.reasons = [.accuracyUnusable]
            out.horizontalAccuracyM = max(a.horizontalAccuracyM ?? 0, 250)
        case .suspect:
            out.reasons = [.positionJump]
        case .unknown, .nominal:
            out.reasons = []
        }
        // A fix that has stopped is still a fix that has stopped, whatever state is pinned on it.
        if a.isFixStale { out.reasons.append(.fixStale) }
        return out
    }
    #endif

    /// Worst reason first, ties broken by declaration order. `sorted(by:)` is NOT stable, so without an
    /// explicit tiebreak two equally-severe reasons (a jump that is also an impossible speed) could swap
    /// places between runs and the banner's headline would flicker.
    private static func ordered(_ reasons: [GPSIntegrityReason], staleAge: TimeInterval,
                                config: Config) -> [GPSIntegrityReason] {
        let rank = { (r: GPSIntegrityReason) -> Int in
            GPSIntegrityReason.allCases.firstIndex(of: r) ?? GPSIntegrityReason.allCases.count
        }
        return reasons.sorted {
            let a = severity(of: $0, staleAge: staleAge, config: config)
            let b = severity(of: $1, staleAge: staleAge, config: config)
            return a == b ? rank($0) < rank($1) : a > b
        }
    }

    /// Severity of one reason. Staleness escalates with age: briefly late is a caution, long gone is
    /// unusable. One odd pair of readings is a caution too. What makes a position suspect is persistence, and
    /// one reading has none: `apply` decides that.
    private static func severity(of reason: GPSIntegrityReason, staleAge: TimeInterval,
                                 config: Config) -> GPSIntegrityState {
        switch reason {
        case .accuracyDegraded:  return .degraded
        case .accuracyUnusable:  return .unreliable
        case .fixStale:          return staleAge >= config.staleUnusableS ? .unreliable : .degraded
        case .positionJump, .impossibleSpeed, .impossibleAcceleration, .simulatedSource:
            return .degraded
        }
    }

    private func courseUsable(_ fix: DeviceFix) -> Bool {
        guard fix.courseDeg != nil else { return false }
        if let acc = fix.courseAccuracyDeg, acc > config.courseAccuracyLimitDeg { return false }
        guard let speed = fix.groundSpeedMps else { return false }
        return speed >= config.courseValidSpeedMps
    }

    private func speedUsable(_ fix: DeviceFix) -> Bool { fix.groundSpeedMps != nil && speedVouchedFor(fix) }

    private func speedVouchedFor(_ fix: DeviceFix) -> Bool {
        fix.speedAccuracyMps.map { $0 <= config.speedAccuracyLimitMps } ?? true
    }
}
