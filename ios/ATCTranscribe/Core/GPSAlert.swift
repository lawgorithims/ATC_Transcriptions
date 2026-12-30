import Foundation

/// The GPS problems worth interrupting a pilot for, least serious first.
///
/// There are only three, and a weak signal is not one of them. A pilot reported the old banner coming on
/// every time the signal got bad, which is every steep turn and every iPad left on a lap. Everything that
/// is not here is shown quietly: the words in the GPS bar, the colour of the symbol, the accuracy ring.
enum GPSAlert: Int, Comparable, CaseIterable, Sendable {
    case lost = 1             // no GPS for two and a half minutes, in flight
    case interference = 2     // no GPS for five minutes, in flight, under a sky that should be giving it
    case falsePosition = 3    // the position stepped away from the flight path and stayed away

    static func < (a: GPSAlert, b: GPSAlert) -> Bool { a.rawValue < b.rawValue }
}

/// Decides when a GPS alert is shown. It decides nothing else: no feature reads it.
///
/// Each kind of alert speaks once. It may speak again only after ten minutes of steady GPS, so a signal that
/// comes and goes cannot open the banner again and again. Something more serious may still speak, once.
///
/// Pure: the time comes in with each update, so a test can fly half an hour in a moment.
struct GPSAlertPolicy: Equatable, Sendable {

    struct Config: Equatable, Sendable {
        /// An iPad shaded on a lap or put in a bag can lose GPS for two minutes, so a loss waits longer than that.
        /// The GPS bar has said "No GPS" from the first ten seconds.
        var lostS = 150.0
        /// Well after the first banner: two within half a minute would be nagging, and an iPad left face down
        /// must not read as interference.
        var interferenceS = 300.0
        /// Past this the aircraft may have landed, and the last good fix says nothing about now.
        var lossMaxS = 1800.0
        /// GPS must be back for this long before a banner goes away, so one stray fix does not blink it.
        var recoveredS = 10.0
        /// Steady GPS for this long makes the next loss a new event.
        var rearmS = 600.0
        /// Only time that was watched counts. A suspended app wakes to one long step, and that is not a loss.
        var maxStepS = 10.0
        /// Flying, where the ground height is known: this high, this fast.
        var flyingAGLft = 500.0
        var flyingKt = 45.0
        /// Flying, where it is not known: faster than a car on a highway, which goes into tunnels.
        var flyingKtNoTerrain = 85.0
        /// Fixes without a speed for this long, and nobody can say it is still flying.
        var noSpeedS = 60.0
        /// For this long, so that one wild reading on the ramp is not a flight.
        var flyingForS = 10.0
        /// A fix coarser than this came from a phone mast or Wi-Fi, not from satellites.
        var noGPSAccuracyM = 1000.0
    }

    /// What the best source says right now.
    struct Live: Equatable, Sendable {
        /// When the fix was made. The same fix seen again is not news of anything.
        var at: Date
        var speedKt: Double?
        var aboveGroundFt: Double?
        /// The device's own receiver, not a Stratux or a Bluetooth puck. Only that one's silence can point to
        /// interference: a flat battery in the other two looks just the same.
        var isOwnReceiver: Bool
    }

    let config: Config
    /// Seconds without GPS since the aircraft was last seen flying; 0 while GPS works or it was not flying.
    private(set) var lostForS = 0.0
    /// The alert now open, whether or not the pilot has silenced alerts.
    private(set) var current: GPSAlert?
    /// The most serious alert since GPS was last steady. Nothing at or below it speaks again.
    private(set) var spoken: GPSAlert?

    private var lastAt: Date?
    private var lastFixAt: Date?
    /// Seconds since the last new fix while it still counts as live. A loss starts from that fix, not from
    /// the moment the app gave up on it.
    private var lateForS = 0.0
    private var goodForS = 0.0
    private var flyingForS = 0.0
    private var notFlyingForS = 0.0
    private var noSpeedForS = 0.0
    private var wasFlying = false
    private var ownReceiver = false

    init(config: Config = .init()) { self.config = config }

    /// Long enough without the device's own GPS for the predicted sky to mean something.
    var isLongLoss: Bool { ownReceiver && lostForS >= config.interferenceS }

    /// `live` is nil when no source gives a GPS position. `goodSky`: the predicted satellites are good.
    /// `displaced`: the integrity monitor has confirmed a position that stepped away and stayed away.
    mutating func update(live: Live?, goodSky: Bool, displaced: Bool, now: Date) {
        let dt = lastAt.map { min(max(now.timeIntervalSince($0), 0), config.maxStepS) } ?? 0
        assert(dt >= 0 && dt <= config.maxStepS, "a step is bounded")
        lastAt = max(now, lastAt ?? now)
        if let live {
            if live.at > (lastFixAt ?? .distantPast) {
                noteFix(live, dt: dt + lateForS)
                lastFixAt = live.at
                lateForS = 0
            } else {
                lateForS = min(lateForS + dt, config.maxStepS)
            }
        } else {
            noteLost(dt: dt + lateForS)
            lateForS = 0
        }
        if goodForS >= config.rearmS, !displaced { spoken = nil }

        if let found = candidate(goodSky: goodSky, displaced: displaced) {
            if spoken.map({ found > $0 }) ?? true { current = found; spoken = found }
        } else if goodForS >= config.recoveredS || !wasFlying {
            current = nil
        }
        assert(current == nil || spoken != nil, "an open alert has spoken")
    }

    /// X on the banner. The same alert, or a lesser one, stays shut until GPS has been steady again.
    mutating func close() { current = nil }

    /// A new flight: anything may speak again.
    mutating func startAfresh() { self = GPSAlertPolicy(config: config) }

    /// The app left the screen. It cannot know what happened since, so the flight has to be seen again.
    mutating func forgetFlight() {
        wasFlying = false
        flyingForS = 0
        notFlyingForS = 0
        noSpeedForS = 0
        lostForS = 0
        goodForS = 0
        lateForS = 0
        current = nil
        lastAt = nil
    }

    private mutating func noteFix(_ live: Live, dt: Double) {
        lostForS = 0
        goodForS += dt
        ownReceiver = live.isOwnReceiver
        // A receiver on its way down sends a few coarse fixes with no speed. They do not say it landed.
        guard let kt = live.speedKt, kt.isFinite else {
            noSpeedForS += dt
            if noSpeedForS >= config.noSpeedS { wasFlying = false; flyingForS = 0 }
            return
        }
        noSpeedForS = 0
        switch isFlying(kt, aboveGroundFt: live.aboveGroundFt) {
        case true?:
            flyingForS += dt
            notFlyingForS = 0
            if flyingForS >= config.flyingForS { wasFlying = true }
        case false?:
            flyingForS = 0
            notFlyingForS += dt
            if notFlyingForS >= config.flyingForS { wasFlying = false }
        case nil:
            flyingForS = 0                  // cannot tell: it proves no flight, and ends none
        }
    }

    private mutating func noteLost(dt: Double) {
        goodForS = 0
        flyingForS = 0
        guard wasFlying else { return }
        lostForS += dt
        if lostForS > config.lossMaxS { wasFlying = false; lostForS = 0 }
    }

    private func isFlying(_ kt: Double, aboveGroundFt: Double?) -> Bool? {
        guard let agl = aboveGroundFt, agl.isFinite else {
            return kt >= config.flyingKtNoTerrain ? true : (kt < config.flyingKt ? false : nil)
        }
        return kt >= config.flyingKt && agl >= config.flyingAGLft
    }

    private func candidate(goodSky: Bool, displaced: Bool) -> GPSAlert? {
        if displaced, wasFlying { return .falsePosition }
        if goodSky, isLongLoss { return .interference }
        return lostForS >= config.lostS ? .lost : nil
    }
}

/// The quiet words: what the GPS bar, the map and the warnings say about the position. Short enough for a
/// phone, and always shown, whether or not alerts are silenced.
enum GPSStatusText {

    /// The word beside the signal bars.
    static func word(_ r: GPSReadout, state: GPSIntegrityState, isApproximate: Bool, now: Date) -> String {
        if r.source == .none { return "No GPS" }
        if r.isLastKnown { return r.at.map { "No GPS " + age(since: $0, now: now) } ?? "No GPS" }
        if r.source == .stratux { return "Good" }
        if isApproximate { return "GPS approx." }
        if state == .suspect { return "GPS doubtful" }
        if state == .unreliable { return "GPS poor" }
        switch quality(r, state: state) {
        case .none, .poor:      return "GPS poor"
        case .fair:             return "Fair"
        case .good, .excellent: return "Good"
        }
    }

    /// The signal bars. They never read better than the colour of the airplane beside them: a fix can claim five
    /// metres and still disagree with the one before it.
    static func quality(_ r: GPSReadout, state: GPSIntegrityState) -> FixQuality {
        if r.isLastKnown { return .none }
        guard r.source == .device else { return r.fixQuality }
        let best: FixQuality = state >= .unreliable ? .poor : state == .degraded ? .fair : .excellent
        return r.fixQuality.rawValue <= best.rawValue ? r.fixQuality : best
    }

    /// One plain sentence for whoever taps the word.
    static func meaning(_ r: GPSReadout, state: GPSIntegrityState, isApproximate: Bool) -> String {
        if r.source == .none { return "No position yet. It appears as soon as GPS answers." }
        if r.isLastKnown {
            return "No GPS fix is coming in. The map and the numbers show the last one, marked as old."
        }
        if r.source == .stratux { return "Position from your Stratux receiver." }
        if isApproximate { return GPSThreatClassifier.preciseLocationOffAdvisory }
        if state == .suspect {
            return "The position moved away from your flight path. It is still shown. Check it against navaids or landmarks."
        }
        if state == .degraded, (r.horizontalAccuracyM ?? .infinity) <= 30 { return "The last few readings did not quite agree." }
        let within = r.horizontalAccuracyM.map { "Your position is good to about \(Int(min($0, 1e6).rounded())) m." }
        return within ?? "GPS is working."
    }

    /// "40 s", "2 min", "1 h 5 min".
    static func age(since: Date, now: Date) -> String {
        let s = now.timeIntervalSince(since)
        guard s.isFinite, s > 0 else { return "0 s" }
        if s < 60 { return "\(Int(s)) s" }
        let min = Int(Swift.min(s, 359_940) / 60)                 // 99 h 59 min: an age, not a crash
        return min < 60 ? "\(min) min" : "\(min / 60) h \(min % 60) min"
    }
}
