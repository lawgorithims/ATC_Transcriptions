import Foundation

/// A plain lat/lon pair — `Sendable`/`Equatable` so it crosses the `ADSBService` actor boundary
/// cleanly (unlike `CLLocationCoordinate2D`). `Codable` so EONET hazard snapshots round-trip
/// through their disk cache. Device GPS will produce one of these later too.
struct Coord: Sendable, Equatable, Hashable, Codable {
    var lat: Double
    var lon: Double
}

/// One ADS-B contact from the online feed, normalized for the UI + corrector.
///
/// Freshness is anchored to **when the snapshot bytes arrived** (`fetchedAt`) minus the
/// server-relative age (`seenPosSec ?? seenSec`), NOT to poll time — so a parked-but-transmitting
/// aircraft ages correctly and can never be made "immortal" by re-stamping it every poll.
struct Aircraft: Identifiable, Equatable, Sendable {
    let hex: String                     // ICAO 24-bit address — stable id
    var id: String { hex }
    var callsign: String? = nil         // trimmed `flight`
    var registration: String? = nil     // `r` — tail / N-number
    var typeCode: String? = nil         // `t`
    var lat: Double? = nil
    var lon: Double? = nil
    var altBaroFt: Int? = nil           // PRESSURE altitude (29.92 set); nil when on the ground
    /// Height above the WGS-84 ellipsoid, from the aircraft's own GPS. A different reference from
    /// `altBaroFt`, often by hundreds of feet: see `TrafficAltitude` before subtracting anything from either.
    var altGeomFt: Int? = nil
    var verticalRateFpm: Double? = nil  // positive is climbing
    var category: String? = nil         // ADS-B emitter category the aircraft sends, "A1"…"C3"
    var onGround: Bool = false
    var gsKt: Double? = nil
    var trackDeg: Double? = nil
    var squawk: String? = nil
    var distanceNm: Double? = nil       // `dst` — distance from the query center
    /// Device instant the snapshot bytes arrived (the freshness anchor).
    var fetchedAt: Date
    /// Seconds since the feed last heard ANY message from this aircraft (`seen`).
    var seenSec: Double
    /// Seconds since the last POSITION message (`seen_pos`), when present.
    var seenPosSec: Double? = nil
    /// When the altitudes above were reported, for a feed that times them apart from the position.
    var altitudeAt: Date? = nil
    /// False for a temporary address or a radar track number, which says nothing about whose aircraft it is.
    var addressIsICAO: Bool = true

    /// Absolute instant this contact was last heard — server-anchored, never poll time.
    var lastSeen: Date { fetchedAt.addingTimeInterval(-(seenPosSec ?? seenSec)) }

    var altitudeTime: Date { altitudeAt ?? lastSeen }

    /// A contact is stale when its last-heard instant is older than `window`.
    func isStale(window: TimeInterval, now: Date = Date()) -> Bool {
        now.timeIntervalSince(lastSeen) > window
    }

    var coordinate: Coord? {
        guard let lat, let lon else { return nil }
        return Coord(lat: lat, lon: lon)
    }

    /// Best spoken label: callsign preferred, else registration.
    var label: String? { callsign ?? registration }

    /// Screenshot/demo contacts for `--demo-traffic`, on the western-New-York corridor the other
    /// demo layers use (`ConvectiveCell.demoCells`, `--demo-flightplan`'s KBOS→KORD routing).
    ///
    /// This exists because traffic was the ONE layer that could not be staged offline. Storms,
    /// hazards, TFRs and the flight plan all have a `--demo-` seam; ADS-B had none, so any frame
    /// showing the app in use had an empty sky in it — and an empty sky is exactly what a broken
    /// feed looks like, which is the thing `ADSBService` works hardest to tell you apart from.
    ///
    /// Positions are FIXED, not relative to the airplane, for the same reason `demoCells` fixes
    /// its own: a demo that moves with the ownship cannot be screenshotted twice the same way.
    /// Tracks and levels are spread on purpose — the chevron carries heading, so six targets all
    /// pointing one way would show off nothing and read as a rendering fault.
    static func demoTargets(now: Date = Date()) -> [Aircraft] {
        func one(_ hex: String, _ callsign: String, _ type: String, _ lat: Double, _ lon: Double,
                 _ altFt: Int, _ track: Double, _ gs: Double, _ seen: Double) -> Aircraft {
            Aircraft(hex: hex, callsign: callsign, registration: nil, typeCode: type,
                     lat: lat, lon: lon, altBaroFt: altFt, altGeomFt: altFt, onGround: false, gsKt: gs,
                     trackDeg: track, squawk: nil, distanceNm: nil, fetchedAt: now,
                     seenSec: seen, seenPosSec: seen)
        }
        return [
            one("a1b2c3", "UAL1187", "B739", 42.78, -77.38, 35_000, 262, 471, 3),
            one("a2c4e6", "DAL455",  "A321", 42.26, -76.58, 31_000,  88, 442, 5),
            one("a3d5f7", "JBU1402", "A320", 42.17, -77.52, 39_000, 301, 489, 2),
            one("a4e6a8", "FDX1572", "B763", 42.97, -76.92, 33_000,  74, 455, 7),
            one("a5f7b9", "SWA2210", "B738", 42.47, -77.86, 37_000, 248, 463, 4),
            // Low and slow, well below the jets: the chevron has to read at GA altitudes too, and a
            // sky of nothing but airliners is not the sky most of this app's pilots fly in.
            one("a6a8c1", "N772SP",  "C172", 42.61, -76.47,  8_500, 176,  109, 6),
        ]
    }

    // MARK: - Decoding (readsb/tar1090 `/v2/point` — adsb.lol today; see LiveAircraftFetcher)

    /// Decode a `/v2/point` response into normalized contacts plus the server clock (for a skew
    /// sanity check at the call site). Tolerant: a malformed `ac` element is skipped (never fatal),
    /// an unreadable `alt_baro` is an unknown altitude, and a number no aircraft can have is dropped
    /// while the aircraft is kept.
    static func decode(_ data: Data, fetchedAt: Date) throws -> (aircraft: [Aircraft], serverNow: Date?) {
        let resp = try JSONDecoder().decode(ADSBResponse.self, from: data)
        // `now` is a unix timestamp; these feeds emit milliseconds — normalize to seconds.
        let serverNow = resp.now.map { Date(timeIntervalSince1970: $0 > 1_000_000_000_000 ? $0 / 1000 : $0) }
        let list = (resp.ac ?? []).compactMap { $0.aircraft(fetchedAt: fetchedAt) }
        return (list, serverNow)
    }
}

/// Wire model for the `{ "now": …, "ac": [ … ] }` response. Kept private to `Aircraft`.
private struct ADSBResponse: Decodable {
    let now: Double?
    let ac: [Raw]?

    struct Raw: Decodable {
        let hex: String?
        let flight: String?
        let r: String?
        let t: String?
        let lat: Double?
        let lon: Double?
        let altBaro: AltBaro?
        let gs: Double?
        let track: Double?
        let squawk: String?
        let seen: Double?
        let seenPos: Double?
        let dst: Double?
        // Shown on the traffic card. Lenient, so an odd value in one of them costs only itself.
        let altGeom: Lenient<Double>?
        let baroRate: Lenient<Double>?
        let geomRate: Lenient<Double>?
        let category: Lenient<String>?

        // Explicit keys: ADS-B uses short snake_case keys; do NOT rely on a global
        // `.convertFromSnakeCase` strategy (it would mangle keys like `r`/`t`).
        enum CodingKeys: String, CodingKey {
            case hex, flight, r, t, lat, lon, gs, track, squawk, seen, dst, category
            case altBaro = "alt_baro"
            case altGeom = "alt_geom"
            case baroRate = "baro_rate"
            case geomRate = "geom_rate"
            case seenPos = "seen_pos"
        }

        func aircraft(fetchedAt: Date) -> Aircraft? {
            guard let hex, !hex.isEmpty else { return nil }
            let cs = flight?.trimmingCharacters(in: .whitespaces)
            let position = FeedNumber.coordinate(lat: lat, lon: lon)
            return Aircraft(
                hex: hex,
                callsign: (cs?.isEmpty == false) ? cs : nil,
                registration: r?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
                typeCode: t?.nilIfEmpty,
                lat: position?.lat, lon: position?.lon,
                altBaroFt: altBaro?.feet,
                altGeomFt: FeedNumber.altitudeFt(altGeom?.value),
                verticalRateFpm: FeedNumber.verticalRateFpm(baroRate?.value) ?? FeedNumber.verticalRateFpm(geomRate?.value),
                category: category?.value?.nilIfEmpty,
                onGround: altBaro?.isGround ?? false,
                gsKt: FeedNumber.speedKt(gs), trackDeg: FeedNumber.trackDeg(track),
                squawk: squawk?.nilIfEmpty,
                distanceNm: FeedNumber.distanceNm(dst),
                fetchedAt: fetchedAt,
                // A contact with no `seen` is treated as ancient so the freshness prune drops it.
                // An age below zero is in the future, and would never go stale.
                seenSec: max(0, seen ?? 1_000_000_000),
                seenPosSec: seenPos.map { max(0, $0) },
                addressIsICAO: !hex.hasPrefix("~"))         // the feed's mark for an address that is not one
        }
    }
}

/// A value that is nil when it cannot be read, instead of failing the whole response around it.
private struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// `alt_baro` is either a number (feet) or the string "ground". Tolerant: anything else is unknown, never
/// ground, which would show an airplane in the air as parked.
private enum AltBaro: Decodable {
    case feet(Int)
    case ground
    case unknown

    var feet: Int? { if case .feet(let f) = self { return f } else { return nil } }
    var isGround: Bool { if case .ground = self { return true } else { return false } }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) {
            self = FeedNumber.altitudeFt(d).map(AltBaro.feet) ?? .unknown
        } else {
            self = (try? c.decode(String.self)) == "ground" ? .ground : .unknown
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
