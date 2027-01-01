import Foundation

/// Decoders for the Stratux web API (github.com/stratux/stratux). Two shapes Obelisk consumes:
///  - one ADS-B target pushed over the `/traffic` WebSocket (the Go `TrafficInfo` struct), and
///  - the ownship GPS/AHRS situation from the `/getSituation` HTTP endpoint (Go `SituationData`).
///
/// Stratux marshals these with Go's default JSON encoder, so the JSON keys are the exact Go field
/// names (e.g. `Icao_addr`, `Position_valid`, `GPSLatitude`). Only the fields Obelisk needs are
/// decoded; everything else in the (large) structs is ignored.

/// One target from the Stratux `/traffic` WebSocket — a subset of `TrafficInfo`.
struct StratuxTraffic: Decodable {
    let icaoAddr: UInt32?
    let tail: String?
    let reg: String?
    let lat: Double?
    let lng: Double?
    let positionValid: Bool?
    let alt: Double?                // feet; a Double so a corrupt value costs the altitude, not the target
    let onGround: Bool?
    let speed: Double?
    let speedValid: Bool?
    let track: Double?
    let distanceMeters: Double?     // `Distance` — metres from ownship (when bearing/dist is valid)
    let ageSec: Double?             // `Age` — seconds since the last position fix (freshness anchor)
    var altAgeSec: Double? = nil    // `AgeLastAlt` — seconds since `Last_alt`
    var lastAlt: String? = nil      // `Last_alt` — on the receiver's own clock. Changes only when a new altitude arrives
    var gnssDiffAltFt: Double? = nil // `Last_GnssDiffAlt` — `Alt` when the difference above was measured
    var extrapolated: Bool? = nil   // `ExtrapolatedPosition` — position and `Alt` are the receiver's guess
    var source: Int? = nil          // `Last_source` — 1 1090ES, 2 UAT, 4 OGN and FLARM, 8 AIS
    var addressType: Int? = nil     // `Addr_type` — 0, 2 and 6 are ICAO addresses
    var altIsGNSS: Bool? = nil      // `Alt` is height above the ellipsoid, not pressure altitude
    var gnssMinusBaroFt: Double? = nil  // `GnssDiffFromBaroAlt`; 0 until the target has sent one
    var verticalRateFpm: Double? = nil
    var squawk: Double? = nil       // the four digits as a number; 0 when not heard
    var emitterCategory: Double? = nil  // GDL90 numbering: 1…7 are A1…A7, 9…15 are B1…B7, 17…19 are C1…C3

    enum CodingKeys: String, CodingKey {
        case icaoAddr = "Icao_addr"
        case tail = "Tail"
        case reg = "Reg"
        case lat = "Lat"
        case lng = "Lng"
        case positionValid = "Position_valid"
        case alt = "Alt"
        case onGround = "OnGround"
        case speed = "Speed"
        case speedValid = "Speed_valid"
        case track = "Track"
        case distanceMeters = "Distance"
        case ageSec = "Age"
        case altAgeSec = "AgeLastAlt"
        case lastAlt = "Last_alt"
        case gnssDiffAltFt = "Last_GnssDiffAlt"
        case extrapolated = "ExtrapolatedPosition"
        case source = "Last_source"
        case addressType = "Addr_type"
        case altIsGNSS = "AltIsGNSS"
        case gnssMinusBaroFt = "GnssDiffFromBaroAlt"
        case verticalRateFpm = "Vvel"
        case squawk = "Squawk"
        case emitterCategory = "Emitter_category"
    }

    /// An altitude older than this is not the target's altitude any more.
    static let maxAltitudeAgeSec: Double = 30
    /// The difference grows with height, so one measured far from the present altitude does not belong to it.
    static let maxGnssDiffAltGapFt: Double = 2_000
    /// The most `GnssDiffFromBaroAlt` can state. A receiver sends a larger number to mean "more than that".
    static let maxGnssMinusBaroFt: Double = 3_125

    /// The altitude this message leaves the target with, given what was known before it.
    ///
    /// ⚠️ STRATUX SENDS ITS WHOLE RECORD WITH EVERY MESSAGE, and only `Last_alt` says whether `Alt` is new. In between,
    /// `AltIsGNSS` goes false on any message that carries no altitude, and `Alt` is moved by the last known climb
    /// rate once the position is over 2 s old. So a reading stands until `Last_alt` changes.
    /// An unknown altitude is sent as `Alt` 0 with a fresh time.
    ///
    /// `previous` is nil for the first message on a connection. There is no telling what its `Alt` is then: a height the
    /// flag no longer marks as GPS, or a guess. The next altitude settles it, half a second later for most aircraft.
    func altitude(receivedAt: Date, after previous: StratuxAltitude?) -> StratuxAltitude {
        // `AgeLastAlt` is worked out once a second, so just after a new altitude it still tells the age of the old one.
        let at = receivedAt.addingTimeInterval(-max(0, altAgeSec ?? ageSec ?? 0))
        if let lastAlt, var same = previous, same.stamp == lastAlt {
            same.at = max(same.at, at)
            return same
        }
        var new = StratuxAltitude(feet: nil, isEllipsoid: altIsGNSS == true, stamp: lastAlt, at: at)
        let isKnown = previous != nil || (altIsGNSS == true && extrapolated != true)
        // FLARM and OGN altitudes are above SEA LEVEL, or built on the receiver's cabin sensor: neither reference.
        let isFromTheAircraft = source == nil || source == Self.source1090 || source == Self.sourceUAT
        if onGround != true, isKnown, isFromTheAircraft, alt != 0 { new.feet = FeedNumber.altitudeFt(alt) }
        return new
    }
    private static let source1090 = 1, sourceUAT = 2

    /// A reading in both references, as far as they are known.
    private func references(_ a: StratuxAltitude, now: Date) -> (pressureFt: Int?, ellipsoidFt: Int?) {
        guard onGround != true, let ft = a.feet, now.timeIntervalSince(a.at) <= Self.maxAltitudeAgeSec else { return (nil, nil) }
        // Measured at `Alt` 0 is a difference that was never sent, or a UAT message with no pressure altitude, whose
        // "difference" is its whole GPS height. A difference of 0 is a real one.
        let diff = gnssMinusBaroFt.flatMap { d in
            guard abs(d) <= Self.maxGnssMinusBaroFt, let at = gnssDiffAltFt, at != 0,
                  abs(at - Double(ft)) <= Self.maxGnssDiffAltGapFt else { return nil as Int? }
            return Int(d)
        }
        return a.isEllipsoid ? (diff.map { ft - $0 }, ft) : (ft, diff.map { ft + $0 })
    }

    /// 1 is an address the aircraft made up for privacy, 3 a radar track number. A Stratux works out a
    /// registration from the number all the same, and it belongs to someone else.
    private var addressIsICAO: Bool { ![1, 3, 4, 5].contains(addressType ?? 0) }

    /// 0 is also what a Stratux sends when it was told no climb rate, so a level target cannot be told from a silent one.
    private var climbFpm: Double? {
        guard onGround != true, speedValid == true, let v = verticalRateFpm, v != 0 else { return nil }
        return FeedNumber.verticalRateFpm(v)
    }

    /// Four octal digits, or nothing: any other number is not a squawk.
    private var squawkCode: String? {
        guard let n = FeedNumber.within(squawk, 1...7777) else { return nil }
        let code = String(format: "%04d", Int(n))
        return code.allSatisfy { "01234567".contains($0) } ? code : nil
    }

    private var categoryCode: String? {
        guard let n = FeedNumber.within(emitterCategory, 1...31).map({ Int($0) }), n % 8 != 0 else { return nil }
        return "\(["A", "B", "C", "D"][n / 8])\(n % 8)"
    }

    /// 24-bit ICAO hex, lowercase (like adsb.lol)
    var hex: String? { icaoAddr.flatMap { $0 == 0 ? nil : String(format: "%06x", $0) } }

    /// Map to Obelisk's `Aircraft`, or nil for a target with no usable identity. `receivedAt` is the
    /// device instant this message arrived — the freshness anchor (Stratux `Age` is the offset back to
    /// the last fix), mirroring the adsb.lol `fetchedAt − seen` model so the same prune works.
    /// `altitude` is the reading `altitude(receivedAt:after:)` gave, which needs the messages before this one.
    func aircraft(receivedAt: Date, altitude reading: StratuxAltitude) -> Aircraft? {
        guard let hex else { return nil }
        let position = (positionValid ?? false) ? FeedNumber.coordinate(lat: lat, lon: lng) : nil
        let ground = onGround ?? false
        let age = max(0, ageSec ?? 0)
        let height = references(reading, now: receivedAt)
        let registration = addressIsICAO ? reg?.stx_trimmedNonEmpty : nil
        var callsign = tail?.stx_trimmedNonEmpty
        // `Tail` starts as the same worked-out registration, with its first letters replaced on some settings.
        if !addressIsICAO, let c = callsign, let r = reg?.stx_trimmedNonEmpty, c.hasSuffix(String(r.dropFirst(2))) { callsign = nil }
        return Aircraft(
            hex: hex,
            callsign: callsign,
            registration: registration,
            lat: position?.lat,
            lon: position?.lon,
            altBaroFt: height.pressureFt,
            altGeomFt: height.ellipsoidFt,
            verticalRateFpm: climbFpm,
            category: categoryCode,
            onGround: ground,
            gsKt: (speedValid ?? true) ? FeedNumber.speedKt(speed) : nil,
            trackDeg: FeedNumber.trackDeg(track),
            squawk: squawkCode,
            // metres → nautical miles. 0 is what a Stratux sends for a target, or for itself, without a position.
            distanceNm: distanceMeters == 0 ? nil : FeedNumber.distanceNm(distanceMeters.map { $0 / 1852.0 }),
            fetchedAt: receivedAt,
            seenSec: age,
            seenPosSec: position == nil ? nil : age,
            altitudeAt: reading.at,
            addressIsICAO: addressIsICAO)
    }
}

/// The last altitude a Stratux target really reported. One message cannot tell, so `StratuxService` keeps it.
struct StratuxAltitude: Equatable, Sendable {
    var feet: Int?              // nil when the target gave none that can be used
    var isEllipsoid: Bool       // height above the WGS-84 ellipsoid, else pressure altitude
    var stamp: String?          // `Last_alt`
    var at: Date
}

/// Ownship GPS/AHRS from the Stratux `/getSituation` HTTP endpoint — a subset of `SituationData`.
struct StratuxSituation: Decodable {
    let lat: Double?            // GPSLatitude
    let lon: Double?            // GPSLongitude
    let fixQuality: Int?        // GPSFixQuality — 0 = none, 1 = 3D GPS, 2 = DGPS/SBAS (WAAS)
    let satellites: Int?        // GPSSatellites — sats in the solution
    let altMSLft: Double?       // GPSAltitudeMSL — feet MSL
    let groundSpeedKt: Double?  // GPSGroundSpeed — knots
    let trueCourse: Double?     // GPSTrueCourse — degrees true
    var altEllipsoidFt: Double? = nil   // GPSHeightAboveEllipsoid — feet; 0 when the receiver has none
    var verticalAccuracyM: Double? = nil // GPSVerticalAccuracy — meters, 95%; 999999 when there is no fix

    enum CodingKeys: String, CodingKey {
        case lat = "GPSLatitude"
        case lon = "GPSLongitude"
        case fixQuality = "GPSFixQuality"
        case satellites = "GPSSatellites"
        case altMSLft = "GPSAltitudeMSL"
        case groundSpeedKt = "GPSGroundSpeed"
        case trueCourse = "GPSTrueCourse"
        case altEllipsoidFt = "GPSHeightAboveEllipsoid"
        case verticalAccuracyM = "GPSVerticalAccuracy"
    }

    /// A Stratux works its ellipsoid height out from its sea-level height, so the two agree however wrong they are.
    /// Only the accuracy tells: the limit AGL refuses at.
    private var hasGoodAltitude: Bool {
        guard let acc = verticalAccuracyM else { return false }
        return acc > 0 && acc <= TerrainElevation.maxVerticalAccuracyM
    }

    /// Normalized ownship GPS for the UI. A (0, 0) latitude/longitude (Stratux's "no fix" sentinel) is
    /// treated as no coordinate.
    var gps: StratuxGPS {
        let coord: Coord? = {
            guard let lat, let lon, !(lat == 0 && lon == 0) else { return nil }
            return FeedNumber.coordinate(lat: lat, lon: lon)
        }()
        // Sanitize the numeric fields HERE, at the one boundary between the untrusted `/getSituation`
        // feed and everything downstream. `/getSituation` is plaintext HTTP from any host on the local
        // Wi-Fi (a faulty or hostile unit included), and a value like GPSAltitudeMSL = 1e19 decodes as a
        // finite Double, survives every merge unchecked, and then traps the app-wide GPS bar at
        // `Int(1e19.rounded())` — a crash in flight. Bounding to sane aviation ranges (and rejecting
        // non-finite values) protects every consumer at once: the bar, the GPS card, and the AGL row.
        // `satellites` is already `Int` (a JSON number outside Int range fails to decode), so only the
        // Double fields can smuggle in a value that traps a later `Int(_:)`.
        return StratuxGPS(coordinate: coord, fixQuality: fixQuality ?? 0,
                          satellites: max(0, min(satellites ?? 0, 64)),
                          altMSLft: FeedNumber.within(altMSLft, FeedNumber.altitudeRangeFt),
                          groundSpeedKt: FeedNumber.speedKt(groundSpeedKt),
                          trackDeg: FeedNumber.trackDeg(trueCourse),
                          altEllipsoidFt: OwnAltitudes.checkedEllipsoidFt(altEllipsoidFt == 0 || !hasGoodAltitude ? nil : altEllipsoidFt, mslFt: altMSLft))
    }
}

/// Ownship GPS state surfaced to the UI / used as the traffic-query center.
struct StratuxGPS: Equatable, Sendable {
    var coordinate: Coord?
    var fixQuality: Int
    var satellites: Int
    var altMSLft: Double?
    var groundSpeedKt: Double?
    var trackDeg: Double?          // GPS true course/track (° true), when the receiver reports one
    /// What traffic is compared with. See `TrafficAltitude`.
    var altEllipsoidFt: Double? = nil

    /// True once the receiver has a usable position fix.
    var hasFix: Bool { fixQuality > 0 && coordinate != nil }

    var fixLabel: String {
        switch fixQuality {
        case 0:  return "no fix"
        case 1:  return "3D GPS"
        case 2:  return "WAAS"
        default: return "fix \(fixQuality)"
        }
    }
}

private extension String {
    /// Trimmed, or nil if empty after trimming (Stratux pads/blank-fills some string fields).
    var stx_trimmedNonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
