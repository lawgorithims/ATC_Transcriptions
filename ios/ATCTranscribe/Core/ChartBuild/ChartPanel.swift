import Foundation

/// Where the map is on an FAA sheet, so the legend, notes and insets around it can be cut away.
///
/// The table is measured from the FAA's own images by `charts/measure_panels.py`. It deliberately does not
/// come from jlmcgraw/aviationCharts, whose clip shapes the server build uses: those are GPL-3.0 and cannot
/// ship inside the app. Everything is stored as degrees or as metres on the sheet's projection, so it still
/// fits when the FAA re-cuts a sheet a few pixels differently next cycle.
struct ChartPanel: Decodable {
    init() {}

    /// Limits in degrees. A side that is missing runs off the sheet, or is a straight line below.
    var w: Double?, s: Double?, e: Double?, n: Double?
    /// Limits that are straight lines on the sheet, in projected metres.
    var sm: Double?, em: Double?, nm: Double?
    /// The ruled border of an enroute chart: four corners, projected metres.
    var quad: [[Double]]?
    /// Areas inside those limits that are not map, and areas outside them that are.
    var cut: [[[Double]]]?, add: [[[Double]]]?
    /// Catalog facts, so the chart list can be drawn with no server at all: [w, s, e, n], base zoom, and the
    /// size of the FAA's download.
    var bounds: [Double]?, z: Int?, bytes: Int?

    func contains(lat: Double, lon: Double, e x: Double, n y: Double) -> Bool {
        if let add, add.contains(where: { Self.inside($0, x, y) }) { return true }
        if let w, lon < w { return false }
        if let s, lat < s { return false }
        if let e, lon > e { return false }
        if let n, lat > n { return false }
        if let sm, y < sm { return false }
        if let em, x > em { return false }
        if let nm, y > nm { return false }
        if let quad, !Self.inside(quad, x, y) { return false }
        if let cut, cut.contains(where: { Self.inside($0, x, y) }) { return false }
        return true
    }

    private static func inside(_ p: [[Double]], _ x: Double, _ y: Double) -> Bool {
        var hit = false, j = p.count - 1
        for i in p.indices {
            let ay = p[i][1], by = p[j][1]
            if (ay > y) != (by > y), x < (p[j][0] - p[i][0]) * (y - ay) / (by - ay) + p[i][0] { hit.toggle() }
            j = i
        }
        return hit
    }

    /// Keyed by catalog pack id ("Denver_SEC", "ENR_L09").
    static func table(_ data: Data) throws -> [String: ChartPanel] { try JSONDecoder().decode([String: ChartPanel].self, from: data) }

    static let bundled: [String: ChartPanel] = {
        guard let u = Bundle.main.url(forResource: "chart_panels", withExtension: "json", subdirectory: "nav")
                ?? Bundle.main.url(forResource: "chart_panels", withExtension: "json"),
              let d = try? Data(contentsOf: u) else { return [:] }
        return (try? table(d)) ?? [:]
    }()
}
