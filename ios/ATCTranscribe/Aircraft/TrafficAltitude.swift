import Foundation

/// Your own altitude in the one reference it can be compared with traffic in.
struct OwnAltitudes: Equatable, Sendable {
    /// Height above the WGS-84 ellipsoid (GPS), in feet.
    var ellipsoidFt: Double?

    init(ellipsoidFt: Double? = nil) {
        self.ellipsoidFt = ellipsoidFt
    }

    /// The device's own GPS. Nothing when the receiver cannot say how good its altitude is, or says it is
    /// poor: the limit AGL refuses at.
    init(device f: DeviceFix) {
        guard let acc = f.verticalAccuracyM, acc > 0, acc <= TerrainElevation.maxVerticalAccuracyM else {
            self.init()
            return
        }
        self.init(ellipsoidFt: Self.checkedEllipsoidFt(f.altitudeEllipsoidalM.map { $0 * GPSReadout.mToFt },
                                                       mslFt: f.altitudeMSLft))
    }

    /// The ellipsoid is never further than this from sea level, anywhere on earth. A receiver that reports a
    /// bigger gap has filled in one of the two with something else.
    static let maxGeoidFt = 400.0

    static func checkedEllipsoidFt(_ ellipsoidFt: Double?, mslFt: Double?) -> Double? {
        guard let e = FeedNumber.within(ellipsoidFt, FeedNumber.altitudeRangeFt),
              let m = FeedNumber.within(mslFt, FeedNumber.altitudeRangeFt), abs(e - m) <= maxGeoidFt else { return nil }
        return e
    }
}

/// How far above or below you another aircraft is.
///
/// ⚠️ ONLY EVER LIKE WITH LIKE. The altitude an aircraft broadcasts is PRESSURE altitude. The altitude on the GPS
/// bar is height above SEA LEVEL. On an ordinary day the two differ by hundreds of feet at the same height, and
/// by more than a thousand up high or in very warm or cold air. Subtracting one from the other gives a number
/// that looks right and can put traffic on the wrong side of you.
///
/// So the difference is taken between two GPS heights above the same ellipsoid, which nearly every ADS-B aircraft
/// also sends. Failing that there is no number, and the map shows none.
///
/// Two pressure altitudes would do as well, but nothing on board gives yours. A Stratux sends one: from a sensor in the
/// CABIN, which is thousands of feet out in a pressurized aircraft, or from a line drawn through what other traffic
/// sends, which is hundreds of feet out when that traffic is all up high.
enum TrafficAltitude {

    /// An aircraft climbing 2,000 ft/min moves 500 ft in this time. Your own altitude is always current, so an
    /// older one of theirs would go on changing the number, and could put it on the wrong side of you.
    /// Not shorter: the online feed is polled every 5 s and adds an age of its own.
    static let maxAgeSec: Double = 15

    /// Feet, positive when the aircraft is above you. nil when the two altitudes cannot be compared.
    static func differenceFt(of ac: Aircraft, from own: OwnAltitudes, now: Date = Date()) -> Double? {
        guard !ac.onGround, now.timeIntervalSince(ac.altitudeTime) <= maxAgeSec else { return nil }
        guard let theirs = ac.altGeomFt, let mine = own.ellipsoidFt else { return nil }
        return Double(theirs) - mine
    }

    /// Whole hundreds of feet. The map and the card both use this one, so they cannot disagree.
    static func hundreds(_ differenceFt: Double) -> Int? {
        FeedNumber.within(differenceFt, -200_000...200_000).map { Int(($0 / 100).rounded()) }
    }

    /// The number beside the symbol: "+5" is 500 ft above, "-70" is 7,000 ft below, "0" is level with you.
    /// A plain hyphen, because the map's bundled font has no other minus sign.
    static func tag(hundreds h: Int) -> String { h > 0 ? "+\(h)" : "\(h)" }

    /// Tags by `Aircraft.hex`. An aircraft whose altitude cannot be compared has none.
    static func tags(for aircraft: [Aircraft], own: OwnAltitudes, now: Date = Date()) -> [String: String] {
        guard own != OwnAltitudes() else { return [:] }
        var out: [String: String] = [:]
        for ac in aircraft.prefix(128) {                        // the most either map draws
            guard let h = differenceFt(of: ac, from: own, now: now).flatMap(hundreds) else { continue }
            out[ac.hex] = tag(hundreds: h)
        }
        return out
    }

    /// As on a TCAS display, the number is drawn on the side the traffic is on.
    static func isBelow(_ tag: String) -> Bool { tag.hasPrefix("-") }

    /// The same difference in words, for the card.
    static func words(hundreds h: Int) -> String {
        h == 0 ? "Same altitude" : "\((abs(h) * 100).grouped) ft \(h > 0 ? "above" : "below")"
    }
}
