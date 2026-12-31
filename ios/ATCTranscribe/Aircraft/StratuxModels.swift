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
    var altAgeSec: Double? = nil    // `AgeLastAlt` — seconds since the last altitude; uptime when there never was one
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
        case altIsGNSS = "AltIsGNSS"
        case gnssMinusBaroFt = "GnssDiffFromBaroAlt"
        case verticalRateFpm = "Vvel"
        case squawk = "Squawk"
        case emitterCategory = "Emitter_category"
    }

    /// An altitude older than this is not the target's altitude any more. It also catches a target that has never
    /// sent one: Stratux gives those `Alt` 0, which would otherwise read as an aircraft at sea level.
    static let maxAltitudeAgeSec: Double = 30
    /// The most `GnssDiffFromBaroAlt` can state. A receiver sends a larger number to mean "more than that".
    static let maxGnssMinusBaroFt: Double = 3_125

    /// The target's altitude in both references, as far as they are known.
    private var altitudes: (pressureFt: Int?, ellipsoidFt: Int?) {
        guard onGround != true, (altAgeSec ?? 0) <= Self.maxAltitudeAgeSec,
              let reported = FeedNumber.altitudeFt(alt) else { return (nil, nil) }
        let diff = gnssMinusBaroFt.flatMap { d in
            d != 0 && abs(d) <= Self.maxGnssMinusBaroFt ? Int(d) : nil
        }
        return altIsGNSS == true ? (diff.map { reported - $0 }, reported) : (reported, diff.map { reported + $0 })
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

    /// Map to Obelisk's `Aircraft`, or nil for a target with no usable identity. `receivedAt` is the
    /// device instant this message arrived — the freshness anchor (Stratux `Age` is the offset back to
    /// the last fix), mirroring the adsb.lol `fetchedAt − seen` model so the same prune works.
    func aircraft(receivedAt: Date) -> Aircraft? {
        guard let icaoAddr, icaoAddr != 0 else { return nil }
        let hex = String(format: "%06x", icaoAddr)          // 24-bit ICAO hex, lowercase (like adsb.lol)
        let position = (positionValid ?? false) ? FeedNumber.coordinate(lat: lat, lon: lng) : nil
        let ground = onGround ?? false
        let age = max(0, ageSec ?? 0)
        let height = altitudes
        return Aircraft(
            hex: hex,
            callsign: tail?.stx_trimmedNonEmpty,
            registration: reg?.stx_trimmedNonEmpty,
            lat: position?.lat,
            lon: position?.lon,
            altBaroFt: height.pressureFt,
            altGeomFt: height.ellipsoidFt,
            verticalRateFpm: ground ? nil : FeedNumber.verticalRateFpm(verticalRateFpm),
            category: categoryCode,
            onGround: ground,
            gsKt: (speedValid ?? true) ? FeedNumber.speedKt(speed) : nil,
            trackDeg: FeedNumber.trackDeg(track),
            squawk: squawkCode,
            distanceNm: FeedNumber.distanceNm(distanceMeters.map { $0 / 1852.0 }),  // metres → nautical miles
            fetchedAt: receivedAt,
            seenSec: age,
            seenPosSec: position == nil ? nil : age)
    }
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
    var pressureAltFt: Double? = nil    // BaroPressureAltitude — feet
    var baroSource: Int? = nil          // BaroSourceType — 0 none, 1…3 a sensor, 4 worked out from ADS-B traffic
    var baroAt: String? = nil           // BaroLastMeasurementTime — on the receiver's own clock, not UTC
    var fixAt: String? = nil            // GPSLastFixLocalTime — the same clock

    enum CodingKeys: String, CodingKey {
        case lat = "GPSLatitude"
        case lon = "GPSLongitude"
        case fixQuality = "GPSFixQuality"
        case satellites = "GPSSatellites"
        case altMSLft = "GPSAltitudeMSL"
        case groundSpeedKt = "GPSGroundSpeed"
        case trueCourse = "GPSTrueCourse"
        case altEllipsoidFt = "GPSHeightAboveEllipsoid"
        case pressureAltFt = "BaroPressureAltitude"
        case baroSource = "BaroSourceType"
        case baroAt = "BaroLastMeasurementTime"
        case fixAt = "GPSLastFixLocalTime"
    }

    /// The receiver's own pressure altitude, or nil when there is no saying it is this aircraft's, now.
    ///
    /// The sensor sits in the CABIN. In a pressurized aircraft it reads 8,000 ft at FL350, so a value the GPS
    /// contradicts by more than weather can account for is dropped. A smaller gap cannot be told from weather.
    var ownPressureAltFt: Double? {
        guard baroSource != 0, let p = FeedNumber.within(pressureAltFt, FeedNumber.altitudeRangeFt),
              let baro = Self.receiverSeconds(baroAt), let fix = Self.receiverSeconds(fixAt),
              abs(fix - baro) <= Self.maxBaroAgeSec,
              let msl = FeedNumber.within(altMSLft, FeedNumber.altitudeRangeFt),
              abs(p - msl) <= Self.maxPressureMinusGPSFt else { return nil }
        return p
    }
    static let maxBaroAgeSec: Double = 15               // what Stratux itself allows
    static let maxPressureMinusGPSFt: Double = 2_000

    /// Seconds on the receiver's clock, which starts at year 1 when it is switched on: "0001-01-01T00:41:30.5Z".
    static func receiverSeconds(_ stamp: String?) -> Double? {
        guard let stamp, stamp.hasSuffix("Z") else { return nil }
        let halves = stamp.dropLast().split(separator: "T")
        guard halves.count == 2 else { return nil }
        let day = halves[0].split(separator: "-").compactMap { Int($0) }
        let time = halves[1].split(separator: ":").compactMap { Double($0) }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard day.count == 3, time.count == 3,
              let midnight = utc.date(from: DateComponents(year: day[0], month: day[1], day: day[2])) else { return nil }
        return midnight.timeIntervalSinceReferenceDate + time[0] * 3600 + time[1] * 60 + time[2]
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
                          altEllipsoidFt: OwnAltitudes.checkedEllipsoidFt(altEllipsoidFt == 0 ? nil : altEllipsoidFt, mslFt: altMSLft),
                          altPressureFt: ownPressureAltFt)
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
    /// The two references traffic altitudes come in. See `TrafficAltitude`.
    var altEllipsoidFt: Double? = nil
    var altPressureFt: Double? = nil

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
