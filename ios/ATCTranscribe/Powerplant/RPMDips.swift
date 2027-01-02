import Foundation

/// RPM that drops at once and comes back, again and again. With a propeller of fixed pitch a cylinder that stops costs RPM within a second or
/// two, and gives it back as fast when it works again: a valve that sticks now and then, a plug, or water in the fuel.
///
/// A hand on the throttle makes RPM drop as well, and rough air a little. So a drop counts only when RPM changes by a twentieth within 2.5
/// seconds, in level flight, from its usual value, and is back there within two minutes. Three drops in a quarter of an hour, all from the
/// same RPM, are enough. A cylinder that cuts out every few seconds never lets RPM settle, and then five looks in a row with a drop are
/// enough. In 4,700 simulated hours of healthy engines, rough air, formation flying, practice maneuvers and carburetor heat among them,
/// neither happened. Such an engine is never steady, so when RPM was changed meanwhile, or nobody listened before, three looks in a row whose
/// RPM swings from the same value say what the usual one is.
///
/// RPM has to be read well for that: in heavy rain or a loud cabin each window of a look can show another one (`EngineLookMaker.clear`).
///
/// A governor holds RPM within 10 or 20, and hides a drop within a second. So with a constant-speed propeller nobody counts drops, but five
/// looks in a row whose RPM swings are a governor that hunts, an engine that surges, or a cylinder that cuts in and out. There half of the
/// swing is enough, up or down. In 5,500 simulated hours of healthy engines with a governor that never lasted for five looks.
///
/// CODING STANDARD: Power of Ten. Fixed storage, no loops over more than three values.
struct RPMDips {
    /// Shares of RPM: the drop; how close its upper RPM has to be to the usual one, and RPM afterward to that; and how much alike all drops
    /// have to begin.
    static let swing = 0.05
    static let governedSwing = 0.025
    static let same = 0.02
    static let alike = 0.03
    /// Level: less climb or descent than this, feet a minute.
    static let levelFpm = 300.0
    /// Seconds: how long the usual RPM is remembered, and how long a lower one (by this share) has to stay to be the usual one.
    static let remembered = 130.0
    static let lower = 0.01
    static let stays = 60.0
    /// Seconds from one drop to the next at least, from a drop until RPM is back at most, and for all drops together at most.
    static let apart = 45.0
    static let backWithin = 120.0
    static let within = 900.0
    static let needed = 3
    /// Looks in a row with a drop, at most so many seconds apart. Between such drops RPM is not all the way back, so its highest value may be a
    /// little further from the usual one. That one is known for so many seconds after it was last seen.
    static let inARow = 5
    static let near = 0.04
    static let known = 600.0
    /// It may be beginning: worth listening without a pause.
    static let hurry = 0.025

    private struct Drop {
        var time = -Double.infinity, from = Double.nan, to = Double.nan
        /// Nobody has counted it yet, because RPM was not steady at its usual value again.
        var isOpen = false
        /// It was seen there, but not steady, as in bumps.
        var wasBack = false
    }

    let isGoverned: Bool
    private(set) var usualRPM = Double.nan
    /// When a steady look had the usual RPM, when any look did, and since when it has been lower.
    private var usualAt = -Double.infinity, knownAt = -Double.infinity, lowerSince = Double.nan
    /// Looks in a row that swing from another RPM than the usual one: how many, from which, and when the last was.
    private var others = 0, otherRPM = Double.nan, otherAt = -Double.infinity
    private var drop = Drop()
    /// The drops that count: when each was and how low RPM went, and where all of them began.
    private var times = SIMD3<Double>(repeating: -.infinity), lows = SIMD3<Double>(repeating: .nan)
    private var from = Double.nan
    private var head = 0
    /// The looks in a row with a drop: how many, when the first and the last were, and the sums of how low and how high RPM went.
    private var row = 0, rowSince = Double.nan, rowAt = -Double.infinity, rowLows = 0.0, rowTops = 0.0
    /// Where the drops began that the pilot knows of, and when the last of them was.
    private var toldFrom = Double.nan, toldAt = -Double.infinity
    private(set) var isNear = false
    /// In this look RPM drops from its usual value, or swings around it. Then it is an engine, and no voice, however far RPM moves.
    private(set) var isDrop = false

    /// Of the drops that were enough: when the first was, and how low RPM went, on average.
    private(set) var since = Double.nan, lowRPM = Double.nan
    /// How high it went, on average. Only of looks in a row.
    private(set) var topRPM = Double.nan

    init(isGoverned: Bool = false) { self.isGoverned = isGoverned }

    /// What was told is over. The usual RPM is still known.
    mutating func startOver() {
        times = SIMD3(repeating: -.infinity)
        lows = SIMD3(repeating: .nan)
        from = .nan
        drop.isOpen = false
        row = 0
        isNear = false
        assert(!from.isFinite && row == 0)
    }

    /// The pilot knows now. As long as RPM goes on to drop from there, it is not told again.
    mutating func wasTold(at time: Double) {
        toldFrom = usualRPM
        toldAt = time
        assert(toldFrom > 0 && since < time)
    }

    /// One look; true when RPM has dropped and come back often enough.
    mutating func take(_ look: EngineLook, isLevel: Bool) -> Bool {
        isNear = false
        if drop.isOpen { follow(look) }
        let isSwinging = look.swing > (isGoverned ? RPMDips.governedSwing : RPMDips.swing), from = isGoverned ? look.rpm : look.top
        if isSwinging && !isUsual(from, at: look.time) { meet(from, at: look.time) } else { others = 0 }
        isDrop = isSwinging && isUsual(from, at: look.time)
        if isDrop { knownAt = look.time }
        if isDrop && look.time - toldAt < RPMDips.within && abs(from / toldFrom - 1) < RPMDips.near {
            toldAt = look.time
            return false
        }
        if addToRow(look, isLevel: isLevel) { return true }
        if look.isHeard && look.isSteady {
            learn(look.rpm, at: look.time)
            return abs(look.rpm / drop.from - 1) < RPMDips.same && count(at: look.time)
        }
        guard !isGoverned, look.time - usualAt < RPMDips.remembered else { isNear = isDrop; return false }
        assert(usualRPM > 0)
        isNear = look.swing > RPMDips.hurry
        // No cylinder makes RPM jump above where the last drop began. Somebody moved the throttle, or RPM was misread.
        if look.swing > RPMDips.swing && look.top > drop.from * (1 + RPMDips.alike) { startOver() }
        guard isLevel, look.swing > RPMDips.swing, abs(look.top / usualRPM - 1) < RPMDips.same,
              look.time - drop.time >= RPMDips.apart else { return false }
        // RPM was not seen at its usual value since the last drop. So this is its way back, and no other drop.
        if drop.isOpen && !drop.wasBack && look.time - drop.time < RPMDips.backWithin { return count(at: look.time) }
        let isEnough = count(at: look.time)
        drop = Drop(time: look.time, from: look.top, to: look.low, isOpen: true)
        return isEnough
    }

    /// While a drop is open: how low RPM goes, and whether it comes back.
    private mutating func follow(_ look: EngineLook) {
        assert(drop.isOpen && drop.from > 0)
        drop.to = min(drop.to, look.isSteady ? look.rpm : look.low)
        if look.isFollowed && look.swing < RPMDips.hurry && abs(look.rpm / drop.from - 1) < RPMDips.same { drop.wasBack = true }
        assert(drop.to <= drop.from)
    }

    private func isUsual(_ rpm: Double, at time: Double) -> Bool {
        abs(rpm / usualRPM - 1) < RPMDips.near && time - knownAt < RPMDips.known
    }

    /// RPM swings from a value that is not the usual one. In three looks in a row it is now.
    private mutating func meet(_ rpm: Double, at time: Double) {
        if time - otherAt > EngineWatch.together || !(abs(rpm / otherRPM - 1) < RPMDips.same) {
            others = 0
            otherRPM = rpm
        }
        others += 1
        otherAt = time
        guard others == RPMDips.needed else { return }
        assert(rpm > 0)
        others = 0
        // The pilot knows that RPM drops. That it goes on at another one is nothing new.
        if time - toldAt < RPMDips.within {
            toldFrom = rpm
            toldAt = time
        }
        usualRPM = rpm
        knownAt = time
        assert(isUsual(rpm, at: time))
    }

    /// True when there was a drop in enough looks in a row, all in level flight. Two looks can share one drop, so there were at least
    /// `needed` of them.
    private mutating func addToRow(_ look: EngineLook, isLevel: Bool) -> Bool {
        let counts = isDrop && isLevel
        if !counts || look.time - rowAt > EngineWatch.together { row = 0 }
        guard counts else { return false }
        if row == 0 { rowSince = look.time; rowLows = 0; rowTops = 0 }
        row += 1
        rowAt = look.time
        rowLows += look.low
        rowTops += look.top
        assert(row <= RPMDips.inARow && rowLows > 0)
        guard row == RPMDips.inARow else { return false }
        since = rowSince
        lowRPM = rowLows / Double(row)
        topRPM = rowTops / Double(row)
        row = 0
        return true
    }

    /// RPM is back where the last drop began, so that one counts. True when there were enough.
    private mutating func count(at time: Double) -> Bool {
        guard drop.isOpen else { return false }
        drop.isOpen = false
        guard time - drop.time < RPMDips.backWithin else { return false }
        assert(drop.from > 0 && drop.to > 0)
        if !(abs(drop.from / from - 1) < RPMDips.alike) {
            times = SIMD3(repeating: -.infinity)
            from = drop.from
        }
        times[head] = drop.time
        lows[head] = drop.to
        head = (head + 1) % RPMDips.needed
        since = times.min()
        lowRPM = lows.sum() / Double(RPMDips.needed)
        assert(head < RPMDips.needed)
        return time - since < RPMDips.within
    }

    /// RPM of a steady look. A lower one is perhaps an engine without one of its cylinders, until it has stayed.
    private mutating func learn(_ rpm: Double, at time: Double) {
        assert(rpm > 0)
        let isLower = rpm < usualRPM * (1 - RPMDips.lower) && time - usualAt < RPMDips.remembered
        if isLower && !lowerSince.isFinite { lowerSince = time }
        if !isLower || time - lowerSince > RPMDips.stays {
            usualRPM = rpm
            usualAt = time
            knownAt = time
            lowerSince = .nan
        }
        assert(usualRPM > 0 && usualAt <= time)
    }
}
