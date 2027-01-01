import Foundation

/// What the traffic card says about one aircraft, as rows of text. Pure, so the wording is tested without a map.
enum TrafficDetails {
    struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    /// Identity first, because that is what the tap asked; then where it is and what it is doing.
    /// A Stratux sends no type, and some aircraft send no registration. The card says so and leaves no gap.
    static func rows(for ac: Aircraft, own: OwnAltitudes, now: Date = Date()) -> [Row] {
        var out: [Row] = []
        func add(_ label: String, _ value: String?) { if let value { out.append(Row(label: label, value: value)) } }

        add("Registration", ac.registration ?? "Not known")
        add("Type", typeText(ac.typeCode) ?? "Not known")
        add("Category", ac.category.flatMap(categoryName))

        if ac.onGround {
            add("Altitude", "On the ground")
        } else if let ft = ac.altBaroFt {
            add("Pressure altitude", "\(ft.grouped) ft")
        } else if let ft = ac.altGeomFt {
            add("GPS altitude", "\(ft.grouped) ft")
        } else {
            add("Altitude", "Not known")
        }
        add("Compared with you", TrafficAltitude.differenceFt(of: ac, from: own, now: now)
            .flatMap(TrafficAltitude.hundreds).map(TrafficAltitude.words))
        if !ac.onGround { add("Vertical speed", ac.verticalRateFpm.map(verticalText)) }
        add("Ground speed", ac.gsKt.map { String(format: "%.0f kt", $0) })
        add("Track", ac.trackDeg.map { String(format: "%03.0f°T", $0) })
        add("Squawk", ac.squawk)
        if ac.addressIsICAO { add("ICAO address", ac.hex.uppercased()) }
        add("Last heard", ageText(ac.lastSeen, now: now))
        return out
    }

    /// Missing from the list is not gone: the online feed empties it for a few seconds each time it re-centers on you.
    static func isGone(_ ac: Aircraft, now: Date = Date()) -> Bool { ac.isStale(window: 30, now: now) }

    /// "Cessna 172 Skyhawk (C172)", or the bare code for a type not in the table.
    static func typeText(_ code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespaces).uppercased(), !code.isEmpty else { return nil }
        return AircraftTypeNames.name(code).map { "\($0) (\(code))" } ?? code
    }

    /// The ADS-B emitter category, in words. nil for a code that states nothing ("A0") or is reserved.
    static func categoryName(_ code: String) -> String? {
        switch code.uppercased() {
        case "A1": return "Light, under 15,500 lb"
        case "A2": return "Small, 15,500 to 75,000 lb"
        case "A3": return "Large, 75,000 to 300,000 lb"
        case "A4": return "High vortex large"
        case "A5": return "Heavy, over 300,000 lb"
        case "A6": return "High performance"
        case "A7": return "Rotorcraft"
        case "B1": return "Glider"
        case "B2": return "Lighter than air"
        case "B3": return "Skydiver"
        case "B4": return "Ultralight or hang glider"
        case "B6": return "Unmanned aircraft"
        case "B7": return "Space vehicle"
        case "C1": return "Emergency vehicle"
        case "C2": return "Service vehicle"
        case "C3": return "Obstruction"
        default:   return nil
        }
    }

    /// To the nearest 100 ft/min. Less than half of that is an altimeter ticking over, not a climb.
    static func verticalText(_ fpm: Double) -> String {
        let r = Int((fpm / 100).rounded()) * 100
        return r == 0 ? "Level" : "\(r > 0 ? "Climbing" : "Descending") \(abs(r).grouped) ft/min"
    }

    static func ageText(_ at: Date, now: Date) -> String {
        let s = Int(max(0, min(now.timeIntervalSince(at), 86_400)))
        return s < 60 ? "\(s) s ago" : "\(s / 60) min ago"
    }

    /// The FAA's own record for a US aircraft: owner, year, serial number, engine. nil for a registration that is
    /// not an N-number. Only opened when the pilot taps it, so nothing is looked up behind their back.
    static func faaRegistryURL(_ registration: String?) -> URL? {
        guard let n = registration?.uppercased(), isUSRegistration(n) else { return nil }
        return URL(string: "https://registry.faa.gov/AircraftInquiry/Search/NNumberResult?nNumberTxt=\(n)")
    }

    /// N, then one to five characters: digits, not starting with 0, ending in at most two letters that are
    /// neither I nor O.
    static func isUSRegistration(_ n: String) -> Bool {
        n.count <= 6 && n.range(of: "^N[1-9][0-9]{0,4}[A-HJ-NP-Z]{0,2}\\z", options: .regularExpression) != nil
    }
}
