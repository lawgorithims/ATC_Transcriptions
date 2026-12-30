import Foundation

/// Where the FAA itself keeps each chart, and which cycle is in force — worked out from the calendar, with no
/// server of ours involved. This is what lets a pilot keep current charts if the chart server ever stops.
enum FAAChartSource {
    /// Any one real cycle fixes all of them: the FAA's 56-day calendar has no exceptions. 24 Dec 2026, 0901Z.
    private static let anchor = Date(timeIntervalSince1970: 1_798_102_860)
    private static let period: TimeInterval = 56 * 86_400

    /// The cycle in force at `now`, spelled as the catalog spells it ("12-24-2026").
    static func cycle(asOf now: Date) -> String {
        let k = (now.timeIntervalSince(anchor) / period).rounded(.down)
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "MM-dd-yyyy"
        return f.string(from: anchor.addingTimeInterval(k * period))
    }

    /// The FAA zip holding pack `id`, or nil for an id that is not an FAA raster chart.
    static func zipURL(_ id: String, cycle: String) -> URL? {
        if id.hasSuffix("_SEC") {
            var name = String(id.dropLast(4))
            if name == "Dallas_Ft_Worth" { name = "Dallas-Ft_Worth" }          // the FAA's one odd spelling
            return URL(string: "https://aeronav.faa.gov/visual/\(cycle)/sectional-files/\(name).zip")
        }
        guard id.hasPrefix("ENR_L") || id.hasPrefix("ENR_H") else { return nil }
        // L06's two halves share a zip, so the file is always the first seven characters.
        return URL(string: "https://aeronav.faa.gov/enroute/\(cycle)/\(id.prefix(7)).zip")
    }

    /// The image inside the zip. Enroute zips can hold several (halves, insets); a sectional holds one.
    static func tiffName(_ id: String) -> String? { id.hasPrefix("ENR_") ? id : nil }

    /// The catalog path the chart server would use, which is also what decides its subscription tier.
    static func catalogPath(_ id: String) -> String {
        (id.hasSuffix("_SEC") ? "sectional/" : id.hasPrefix("ENR_H") ? "ifrhigh/" : "ifr/") + id + ".mbtiles"
    }

    /// Should the server's catalog be used, given the cycle this device last built for itself?
    /// Yes as soon as the server has the same cycle or a newer one: its packs are smaller and quicker.
    static func serverHasCaughtUp(server: Date?, built: Date?) -> Bool {
        guard let built else { return true }
        guard let server else { return false }
        return server >= built
    }
}
