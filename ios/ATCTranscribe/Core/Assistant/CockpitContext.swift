import Foundation

/// What the assistant knows about THIS flight, as short dated facts the model may quote but never
/// compute from.
///
/// SAFETY RULE: every number here comes from the app's own deterministic code — the aircraft profile
/// the pilot entered, the trusted GPS position, the NRST glide assessment, the stored METAR — and
/// carries its source and age. The model is told to repeat these, not derive new ones. "How far can I
/// glide" is answered by the NRST engine's figures, not by a language model multiplying numbers.
struct CockpitFact: Hashable, Sendable, Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

struct CockpitContext: Sendable, Equatable {
    let facts: [CockpitFact]
    let takenAt: Date

    static let empty = CockpitContext(facts: [], takenAt: .distantPast)

    /// The block placed in the prompt.
    var promptBlock: String {
        facts.map { "- \($0.label): \($0.value)" }.joined(separator: "\n")
    }
}

/// Plain values gathered from the app, so `CockpitContext.build` is a pure function a test can drive.
struct CockpitInputs: Sendable {
    struct Aircraft: Sendable {
        var callsign = "", type = ""
        var glideRatio: Double?, bestGlideKts: Int?, cruiseKts: Int?, burnGPH: Double?
        var vRefKts: Int?, landingOver50Ft: Double?, mtowLb: Int?
        var turnbackFtAGL: Int?, turnbackDensityAltFt: Int?
        var isRotorcraft = false
    }
    struct Nearby: Sendable {
        var ident: String
        var name: String
        var distanceNm: Double
        var bearingTrueDeg: Double
        /// From the NRST glide assessment, when one is current: "in glide, 1,800 ft to spare".
        var glide: String?
        var category: String?
        var longestRunwayFt: Double?
        var coord: Coord
    }

    var aircraft: Aircraft?
    var position: Coord?
    /// GPS was lost: `position` is where the aircraft was, taken at `positionAt` when that is known.
    var positionIsOld = false
    var positionAt: Date?
    var altitudeFtMSL: Double?
    var groundSpeedKt: Double?
    var trackDeg: Double?
    var gpsSource: String?
    var flightPlan: String = ""
    /// (role, ident) for departure / destination / alternate, in that order.
    var planAirports: [(role: String, ident: String)] = []
    var nearest: [Nearby] = []
    var nearestFromGlideModel = false
    var weather: [LastKnownWeather.Entry] = []
    var activeApproach: String?
    var now: Date = Date()
}

extension CockpitContext {
    static func build(_ i: CockpitInputs) -> CockpitContext {
        var f: [CockpitFact] = []

        // Aircraft.
        if let a = i.aircraft {
            let name = [a.callsign, a.type].filter { !$0.isEmpty }.joined(separator: " ")
            var bits: [String] = []
            if let g = a.glideRatio {
                bits.append("best glide \(fmt(g)):1" + (a.bestGlideKts.map { " at \($0) kt" } ?? ""))
            }
            if let c = a.cruiseKts { bits.append("cruise \(c) kt TAS") }
            if let b = a.burnGPH { bits.append("burn \(fmt(b)) gph") }
            if let v = a.vRefKts { bits.append("Vref \(v) kt") }
            if let l = a.landingOver50Ft { bits.append("landing over 50 ft obstacle \(Int(l)) ft") }
            if let m = a.mtowLb { bits.append("max takeoff weight \(m) lb") }
            if let t = a.turnbackFtAGL {
                bits.append("pilot's turn-back minimum \(t) ft AGL" + (a.turnbackDensityAltFt.map { " (set at density altitude \($0) ft)" } ?? ""))
            }
            if a.isRotorcraft { bits.append("rotorcraft") }
            f.append(CockpitFact(label: "Aircraft", value: (name.isEmpty ? "Unnamed profile" : name)
                                 + (bits.isEmpty ? " (no performance figures entered)" : ": " + bits.joined(separator: ", "))))
        } else {
            f.append(CockpitFact(label: "Aircraft", value: "none selected (no performance figures available)"))
        }

        // Position.
        if let p = i.position {
            var bits: [String] = []
            if let ref = i.nearest.first, let brg = HoldingPattern.course(from: ref.coord, to: p) {
                let d = HoldingPattern.distanceNm(ref.coord, p)
                bits.append(d < 1 ? "over \(ref.ident)" : "\(fmt(d)) NM \(compass(brg)) of \(ref.ident)")
            } else {
                bits.append(String(format: "%.3f, %.3f", p.lat, p.lon))
            }
            if let a = i.altitudeFtMSL { bits.append("\(grouped(a)) ft MSL") }
            if let g = i.groundSpeedKt { bits.append("groundspeed \(Int(g.rounded())) kt") }
            if let t = i.trackDeg { bits.append("track \(String(format: "%03d", Int(t.rounded()) % 360))° true") }
            if let s = i.gpsSource { bits.append("from \(s)") }
            if i.positionIsOld, let at = i.positionAt { bits.append(ageText(i.now.timeIntervalSince(at))) }
            f.append(CockpitFact(label: i.positionIsOld ? "Last GPS position (GPS lost, not current)" : "Position",
                                 value: bits.joined(separator: ", ")))
        } else {
            f.append(CockpitFact(label: "Position", value: "unavailable (no trusted GPS fix)"))
        }

        if !i.flightPlan.isEmpty { f.append(CockpitFact(label: "Flight plan", value: i.flightPlan)) }
        if let ap = i.activeApproach { f.append(CockpitFact(label: "Active approach", value: ap)) }

        // Nearest airports.
        if !i.nearest.isEmpty {
            let lines = i.nearest.prefix(3).map { n -> String in
                var s = "\(n.ident) (\(n.name)) \(fmt(n.distanceNm)) NM at \(String(format: "%03d", Int(n.bearingTrueDeg.rounded()) % 360))° true"
                if let g = n.glide { s += ", \(g)" }
                if let r = n.longestRunwayFt { s += ", longest runway \(grouped(r)) ft" }
                if let c = n.category, c != "—" { s += ", \(c)" }
                return s
            }
            let source = i.nearestFromGlideModel ? "ranked by the app's glide assessment" : "by distance; glide reach not computed"
            let from = i.positionIsOld ? "measured from the last GPS position, not from where the aircraft is now; " : ""
            f.append(CockpitFact(label: "Nearest airports (\(from)\(source))", value: lines.joined(separator: "; ")))
        }

        // Weather, each with its age.
        for w in i.weather {
            let age = w.ageMinutes(now: i.now)
            let ageText = age < 90 ? "\(age) min old" : "\(age / 60) h \(age % 60) min old — may be out of date"
            f.append(CockpitFact(label: "METAR \(w.station) (\(ageText), \(w.category))", value: w.raw))
        }
        let haveWx = Set(i.weather.map(\.station))
        let missing = i.planAirports.filter { p in !haveWx.contains(p.ident.uppercased()) && !haveWx.contains("K" + p.ident.uppercased()) }
        if !missing.isEmpty {
            f.append(CockpitFact(label: "Weather not stored", value: missing.map { "\($0.role) \($0.ident)" }.joined(separator: ", ")))
        }

        return CockpitContext(facts: f, takenAt: i.now)
    }

    static func fmt(_ d: Double) -> String {
        d.rounded() == d || d >= 20 ? String(Int(d.rounded())) : String(format: "%.1f", d)
    }

    /// "40 s old", "12 min old".
    static func ageText(_ seconds: TimeInterval) -> String {
        let s = seconds.isFinite ? min(max(seconds, 0), 86_400) : 86_400
        return s < 90 ? "\(Int(s)) s old" : "\(Int(s / 60)) min old"
    }

    static func grouped(_ d: Double) -> String {
        let n = NumberFormatter(); n.numberStyle = .decimal; n.maximumFractionDigits = 0
        n.locale = Locale(identifier: "en_US_POSIX"); n.usesGroupingSeparator = true; n.groupingSeparator = ","
        return n.string(from: NSNumber(value: d.rounded())) ?? String(Int(d))
    }

    /// 16-point compass for "12 NM NE of KBED".
    static func compass(_ deg: Double) -> String {
        let points = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        return points[Int((deg.truncatingRemainder(dividingBy: 360) + 11.25) / 22.5) % 16]
    }
}

// MARK: - Snapshot from the running app

extension CockpitContext {
    /// Reads the app's live state once. Cheap: a handful of property reads and at most a few
    /// airport-database queries when no NRST assessment is current.
    @MainActor
    static func snapshot(model: AppModel, weather lastKnown: LastKnownWeather? = nil, now: Date = Date()) -> CockpitContext {
        let weather = lastKnown ?? .shared
        var i = CockpitInputs()
        i.now = now
        if let a = model.selectedAircraft {
            i.aircraft = .init(callsign: a.callsign, type: a.type, glideRatio: a.glideRatio, bestGlideKts: a.bestGlideKts,
                               cruiseKts: a.cruiseKts, burnGPH: a.burnGPH, vRefKts: a.vRefKts,
                               landingOver50Ft: a.landingOver50Ft, mtowLb: a.mtowLb,
                               turnbackFtAGL: a.turnbackMinimumFtAGL, turnbackDensityAltFt: a.turnbackSetAtDensityAltitudeFt,
                               isRotorcraft: a.isRotorcraft ?? false)
        }
        i.position = model.presentPosition
        i.positionIsOld = model.presentPositionIsOld
        i.positionAt = i.positionIsOld ? model.gpsReadout.at : nil
        if i.position != nil {
            let r = i.positionIsOld ? GPSReadout.none : model.gpsReadout   // old numbers are not facts about now
            i.altitudeFtMSL = r.isAltitudeOld ? nil : r.altitudeFtMSL
            i.groundSpeedKt = r.isSpeedOld ? nil : r.groundSpeedKt
            i.trackDeg = r.isTrackOld ? nil : r.trackDeg
            i.gpsSource = r.source == .stratux ? "Stratux GPS" : r.source == .device ? "device GPS" : nil
        }
        if let plan = model.flightPlan {
            i.flightPlan = plan.contextBlock
            i.planAirports = [("departure", plan.departure), ("destination", plan.destination), ("alternate", plan.alternate)]
                .filter { !$0.1.isEmpty }.map { (role: $0.0, ident: $0.1) }
        }
        if let ap = model.activeApproach { i.activeApproach = "\(ap.name) at \(ap.airport)" }

        if let nrst = model.nrstAssessment, now.timeIntervalSince(nrst.generatedAt) < 300 {
            i.nearestFromGlideModel = true
            i.nearest = nrst.candidates.prefix(3).map { c in
                let glide: String
                switch c.reachability {
                case .clear:
                    glide = "in glide" + (c.arrivalMarginFt.map { ", \(grouped($0)) ft to spare above a 1,000 ft arrival" } ?? "")
                case .caution(let why):
                    glide = "in glide, caution: " + (why == .thinMargin ? "thin arrival margin" : "terrain along the path not verified")
                case .blocked(let nm): glide = "terrain blocks the glide path at \(fmt(nm)) NM"
                case .outOfGlide: glide = "out of glide range"
                case .notChecked: glide = "glide range not known, no current altitude"
                }
                return .init(ident: c.airport.icao.isEmpty ? c.airport.ident : c.airport.icao, name: c.airport.name,
                             distanceNm: c.distanceNm, bearingTrueDeg: c.bearingTrueDeg, glide: glide,
                             category: c.category.rawValue, longestRunwayFt: c.longestRunwayFt, coord: c.airport.coord)
            }
        } else if let p = i.position {
            let fields = AirportData.airportsNear(p, radiusNm: 40, limit: 24)
                .filter { $0.isOperational && $0.isPublicUse && ($0.siteType.isEmpty || $0.siteType == "A") }
                .map { ($0, HoldingPattern.distanceNm(p, $0.coord)) }
                .sorted { $0.1 < $1.1 }
                .prefix(3)
            i.nearest = fields.map { a, d in
                let longest = AirportData.runways(airport: a.ident).compactMap(\.lengthFt).max()
                return .init(ident: a.icao.isEmpty ? a.ident : a.icao, name: a.name, distanceNm: d,
                             bearingTrueDeg: HoldingPattern.course(from: p, to: a.coord) ?? 0, glide: nil,
                             category: nil, longestRunwayFt: longest, coord: a.coord)
            }
        }

        var idents = i.planAirports.map(\.ident)
        if let n = i.nearest.first { idents.append(n.ident) }
        var seen = Set<String>()
        i.weather = idents.compactMap { weather.entry($0, now: now) }.filter { seen.insert($0.station).inserted }
        return build(i)
    }
}
