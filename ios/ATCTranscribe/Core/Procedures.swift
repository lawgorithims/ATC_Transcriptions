import Foundation

/// One published FAA terminal procedure/chart for an airport (from the bundled d-TPP index).
struct AirportProcedure: Identifiable, Equatable {
    /// The ForeFlight-style tab a chart is grouped under.
    enum Category: String, CaseIterable { case airport, departure, arrival, approach, other }

    let code: String        // raw FAA d-TPP chart_code: IAP/DP/ODP/STR/APD/MIN/LAH/HOT/CVFP/DVA
    let name: String        // e.g. "ILS OR LOC RWY 04R", "TAKEOFF MINIMUMS", "HOT SPOT"
    let pdf: String         // plate filename, e.g. "00058IL4R.PDF"
    var id: String { code + "|" + name + "|" + pdf }

    /// Bucket the raw FAA chart code into a display tab. The combined MIN booklet is split by its
    /// chart name — takeoff minimums → Departure, alternate minimums → Arrival, the rest → Other —
    /// so it appears where a pilot looks for it (matches the user's tab spec).
    var category: Category {
        switch code {
        case "IAP", "CVFP":       return .approach
        case "DP", "ODP":         return .departure
        case "STR":               return .arrival
        case "APD", "HOT", "LAH": return .airport
        case "MIN":
            let n = name.uppercased()
            if n.contains("ALTERNATE") { return .arrival }
            if n.contains("TAKEOFF") || n.contains("DEPARTURE") { return .departure }
            return .other
        default:                  return .other
        }
    }

    /// The FAA plate PDF for the bundled chart cycle (nil when there's no cycle/plate on file).
    var plateURL: URL? {
        guard !pdf.isEmpty, !Procedures.cycle.isEmpty else { return nil }
        return URL(string: "https://aeronav.faa.gov/d-tpp/\(Procedures.cycle)/\(pdf)")
    }
}

/// Lazy reader for the bundled `procedures.json` (built by `Tools/build_procedures.py` from the FAA
/// d-TPP metafile), keyed by ICAO ident. This is the procedure LIST + plate references — not coded
/// ARINC-424 geometry. A missing resource degrades to empty. Mirrors `NavMeta`'s load-once pattern.
enum Procedures {
    private struct DTO: Decodable {
        let cycle: String
        let from: String?          // cycle effective date, ISO "2026-07-09"
        let to: String?            // cycle expiry date, ISO "2026-08-06"
        let airports: [String: [Rec]]
        let regions: [String: [String]]?    // region name → [ICAO] for bundle downloads
        struct Rec: Decodable { let c: String; let n: String; let f: String }
    }
    private static var dataStore: DTO = load()
    private static var data: DTO { dataStore }

    /// Re-read the index against the CURRENT active URL. Production resolves once per launch on
    /// purpose (a downloaded cycle takes effect next launch, never mid-session) — this exists so a
    /// test that installs a NavDataUpdate override in the SAME process does not leave the shared
    /// value bound to its fixture, which would starve every later plate test. Mirrors
    /// `CIFP.reopenForTests` and `Airways.reopenForTests`, and became necessary the moment this
    /// stopped reading from Bundle.main. Test-only.
    static func reloadForTests() { dataStore = load() }

    /// The FAA chart cycle the bundled index was built for (e.g. "2607"); "" when missing.
    static var cycle: String { data.cycle }

    /// Published charts for an airport, in the file's order (FAA groups them by kind already).
    static func forAirport(_ ident: String) -> [AirportProcedure] {
        // Both identifier forms — procedures.json keys 707 charted airports by their bare FAA code
        // while the UI asks with the ICAO one. See `AirportKey`.
        AirportKey.resolving(ident) { key in
            (data.airports[key] ?? []).map { AirportProcedure(code: $0.c, name: $0.n, pdf: $0.f) }
        }
    }

    /// Every distinct FAA chart code in the bundled index. Small (8 in the shipped cycle: IAP, MIN, DP,
    /// STR, APD, HOT, ODP, LAH) and used to assert that the type-icon vocabulary covers the whole
    /// catalogue — a new code in a future cycle would otherwise show a generic document icon with no
    /// warning. Not on a hot path.
    static func allChartCodes() -> Set<String> {
        var out = Set<String>()
        for recs in data.airports.values {                        // bounded by the bundled index (rule 2)
            for r in recs where !r.c.isEmpty { out.insert(r.c) }
        }
        assert(out.count <= 64, "unexpectedly many distinct chart codes")
        return out
    }

    /// Does the airport publish ANY chart? A cheap membership test (no `[AirportProcedure]` allocation) —
    /// used by the hot nearby-airport filters that scan up to 120 candidates per GPS update.
    static func hasAirport(_ ident: String) -> Bool {
        // Both forms, like forAirport — this gates whether a field is offered at all, so a namespace
        // miss here hides an airport that publishes 1,271 approach plates across the 707 affected.
        let (given, alternate) = AirportKey.forms(ident)
        if !(data.airports[given]?.isEmpty ?? true) { return true }
        return given == alternate ? false : !(data.airports[alternate]?.isEmpty ?? true)
    }

    /// Test seam / lazy-load probe (0 when the resource is missing).
    static var airportCount: Int { data.airports.count }

    // MARK: - Chart cycle validity (28-day d-TPP cycle)

    /// FAA d-TPP cycles transition at 0901Z on the boundary dates — anchor to that instant, not local
    /// midnight, so the currency banner flips at the real cutover regardless of the device timezone (C10).
    private static let cycleBoundary: TimeInterval = 9 * 3600 + 60   // 0901Z

    static var effectiveDate: Date? { Self.parseISO(data.from)?.addingTimeInterval(cycleBoundary) }
    static var expiryDate: Date? { Self.parseISO(data.to)?.addingTimeInterval(cycleBoundary) }
    /// The plain days from the file. `DataProvenance` adds the 0901Z changeover itself, so handing it
    /// `expiryDate` added it twice and kept an expired cycle current until 18:02Z.
    static var provenance: DataProvenance {
        DataProvenance(source: "FAA d-TPP", cycle: data.cycle, effective: Self.parseISO(data.from),
                       expires: Self.parseISO(data.to), ingestedAt: nil)
    }
    /// Past the cycle's expiry instant? (false when no date is bundled — don't nag without data.)
    static func isExpired(asOf now: Date = Date()) -> Bool {
        guard let exp = expiryDate else { return false }
        return now >= exp
    }
    /// Whole days until the cycle expires (negative once expired; nil when unknown). Counted in UTC so it
    /// doesn't drift with the device timezone.
    static func daysUntilExpiry(asOf now: Date = Date()) -> Int? {
        guard let exp = expiryDate else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        return cal.dateComponents([.day], from: now, to: exp).day
    }

    // MARK: - Region bundles

    static var regionNames: [String] { (data.regions?.keys).map { $0.sorted() } ?? [] }
    static func airports(inRegion region: String) -> [String] { data.regions?[region] ?? [] }

    private static func parseISO(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    private static func load() -> DTO {
        // ⚠️ `activeURL`, NOT Bundle.main. `Procedures.cycle` comes out of this file and is
        // interpolated into every plate URL (plateURL, above), so binding it to the bundle meant the
        // plate cycle could only ever advance with an App Store release. It did not: the shipped
        // index sat at cycle 2607 past its 2026-08-06 expiry, the FAA aged that cycle off aeronav,
        // and every approach plate in the app returned 404 for 74 days. Nothing reported it, because
        // from the app's side a 404 is just a failed download.
        //
        // Resolving here means a downloaded index moves the plate cycle with it, and the whole
        // feature follows — the list, the URLs, and the cache keys derived from them.
        let url = NavDataUpdate.activeURL(.procedures)
        guard let url, let d = try? Data(contentsOf: url),
              let dto = try? JSONDecoder().decode(DTO.self, from: d)
        else { return DTO(cycle: "", from: nil, to: nil, airports: [:], regions: nil) }
        // The FAA leaves cancelled charts in its list, pointing at a file that does not exist. Listed, they are
        // rows that can never open, and a region download that can never finish.
        let live = dto.airports.mapValues { $0.filter { $0.f != "DELETED_JOB.PDF" } }.filter { !$0.value.isEmpty }
        return DTO(cycle: dto.cycle, from: dto.from, to: dto.to, airports: live,
                   regions: dto.regions?.mapValues { $0.filter { live[$0] != nil } })
    }
}
