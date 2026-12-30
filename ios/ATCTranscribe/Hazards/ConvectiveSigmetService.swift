import Foundation

/// Feed status surfaced to the UI. `missing` names the products that could not be updated.
typealias ConvectiveStatus = HazardFeedState

/// One pass over the bulletin feeds, kept apart by source: after `ConvectiveCellMerge` nobody can tell
/// which feed a cell came from, so a feed that failed could not be carried over.
struct ConvectiveFetch: Sendable {
    /// Cells of each source that answered. A source that failed is absent, never empty.
    var cells: [ConvectiveSource: [ConvectiveCell]] = [:]
    /// Why the others failed.
    var errors: [ConvectiveSource: String] = [:]
}

/// Network seam so the poller's lifecycle is unit-testable without hitting the AWC.
protocol ConvectiveFetching: Sendable {
    func fetchActive() async -> ConvectiveFetch
}

/// # Why Convective SIGMETs, and not the radar the map already draws
///
/// The alert needs three things from its source: a shape, a height, and a velocity. Of everything
/// available to a tablet in a cockpit, this product is the only one that states all three in a payload
/// small enough to fetch over a cellular link at altitude.
///
///   * **RainViewer** (`RainViewerService`, already shipping) is a flat raster of surface reflectivity.
///     No tops, no bases, no motion vector — and nothing recoverable from a PNG tile. It is the picture,
///     and it stays the picture.
///   * **MRMS** has exactly the right fields and is now read — see `MRMSEchoTopService`. It is the only
///     source that finds a storm nobody reported, and it supplies a MEASURED top per cell. It is a
///     separate service rather than a fourth feed here because it is position-dependent (one frame is a
///     7000 × 3500 grid, so the decode is windowed around the aircraft) and because its motion has to be
///     derived from two frames rather than read off a bulletin.
///   * **Convective SIGMETs** (this file) carry the polygon, `altitudeHi` tops, `altitudeLow` bases, an
///     explicit motion vector and an issue time, in about 4 KB for the whole of CONUS. They are also what
///     ATC and dispatch are working from, so an alert built on them says the same thing the controller
///     offering a deviation is looking at.
///
/// ## What this therefore does NOT catch, which matters
///
/// A Convective SIGMET is issued for an area of thunderstorms with ~40% coverage or more, a line of them,
/// or any single cell that is severe or has ¾-inch hail or a tornado. **An isolated, non-severe cell may
/// legitimately have no Convective SIGMET at all.** That gap is a property of the product, not of this
/// code, and closing it is what the other three sources are for: this fetcher also reads CWAs (issued
/// BELOW SIGMET criteria) and per-storm NWS Severe Thunderstorm and Tornado Warnings, and `MRMSEchoTopService`
/// measures echo tops directly. The banner still names what it read, because which source found a cell
/// determines what is known about it.
struct LiveConvectiveFetcher: ConvectiveFetching {

    /// The three bulletin feeds, in the order they are named to the pilot.
    static let sources: [ConvectiveSource] = [.sigmet, .cwa, .warning]

    /// `hazard=conv` filters server-side to convective SIGMETs; the parser re-checks anyway.
    private static let sigmets = "https://aviationweather.gov/api/data/airsigmet?format=json&hazard=conv"
    /// Center Weather Advisories. No hazard filter exists on this endpoint, and filtering on the
    /// response's `hazard` field would drop the severe-thunderstorm ones — see `CWAParser`.
    private static let cwas = "https://aviationweather.gov/api/data/cwa?format=json"
    /// Per-storm NWS warnings, both kinds (the API takes a comma-separated list). The whole active set
    /// for the United States is a couple of kilobytes on most days.
    private static let warnings = "https://api.weather.gov/alerts/active"
                                + "?event=Severe%20Thunderstorm%20Warning,Tornado%20Warning"

    /// The transport (tests replace it).
    var load: @Sendable (URLRequest, String) async throws -> (Data, URLResponse) = {
        try await NetworkActivity.data(for: $0, $1, .hazards)
    }

    func fetchActive() async -> ConvectiveFetch {
        // Every source reports its own failure, so an outage can never look like fair weather. The
        // service decides what to keep: see `ConvectiveSigmetService.merge`.
        async let sigmet = cells(Self.sigmets, "Convective SIGMETs") { ConvectiveSigmetParser.decode($0) }
        async let cwa = cells(Self.cwas, "Center Weather Advisories") { CWAParser.decode($0) }
        async let warning = cells(Self.warnings, "Thunderstorm and tornado warnings") { SevereWarningParser.decode($0) }
        let results = await [(ConvectiveSource.sigmet, sigmet), (.cwa, cwa), (.warning, warning)]
        var out = ConvectiveFetch()
        for (source, result) in results {                       // bounded: 3 (rule 2)
            switch result {
            case .success(let c): out.cells[source] = c
            case .failure(let e): out.errors[source] = e.localizedDescription
            }
        }
        return out
    }

    private func cells(_ address: String, _ label: String,
                       _ parse: @Sendable (Data) -> [ConvectiveCell]?) async -> Result<[ConvectiveCell], Error> {
        guard let url = URL(string: address) else { return .failure(URLError(.badURL)) }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.setValue("Obelisk/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await load(req, label)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // 204 is how the AWC says "nothing active", and it is the usual answer on both bulletin
            // endpoints. It is a success with an empty body, not an error.
            if code == 204 { return .success([]) }
            guard code == 200 else { return .failure(URLError(.badServerResponse)) }
            // A 200 that cannot be read is a failure. Only a readable, empty answer means "none".
            guard let cells = parse(data) else { return .failure(URLError(.cannotParseResponse)) }
            return .success(cells)
        } catch {
            return .failure(error)
        }
    }
}

/// Limits shared by the three bulletin parsers.
enum ConvectiveFeed {
    /// Records read from one feed. Far above any real day's national total, so no storm is cut because of
    /// where it sits in the feed. The alert's own cap (`ConvectiveAlert.maxCells`) is applied later, by
    /// `nearest`, where the airplane's position is known.
    static let maxRows = 1_000

    /// The cells to alert on and draw when there are more than `limit`: the nearest to the airplane, or
    /// the most severe when there is no position. `cut` is how many were left out, for the pilot to see.
    static func nearest(_ cells: [ConvectiveCell], to here: Coord?,
                        limit: Int = ConvectiveAlert.maxCells) -> (kept: [ConvectiveCell], cut: Int) {
        guard cells.count > limit, limit > 0 else { return (cells, 0) }
        let ranked: [ConvectiveCell]
        if let here, ConvectiveAlert.isPlausible(here) {
            ranked = cells.map { (cell: $0, nm: ConvectiveAlert.distanceNm(from: here, toPolygon: $0.polygon)) }
                .sorted { $0.nm < $1.nm }.map(\.cell)
        } else {
            ranked = cells.sorted { ($0.severity ?? 0) > ($1.severity ?? 0) }
        }
        return (Array(ranked.prefix(limit)), cells.count - limit)
    }

    /// Feet, or nil (unknown, which alerts at every altitude) for a value no storm can have. Also keeps a
    /// corrupt number away from the `Int` conversions in the alert's text, which would crash.
    static func plausibleFt(_ ft: Double?) -> Double? {
        guard let ft, ft.isFinite, (0...100_000).contains(ft) else { return nil }
        return ft
    }
}

/// Pure AWC-JSON → `ConvectiveCell` parsing, so every field mapping below is unit-testable against a
/// captured payload and none of it needs a network.
enum ConvectiveSigmetParser {

    /// One AWC record. Every field is optional because the feed omits rather than nulls, and a single
    /// malformed record must not take the snapshot with it.
    private struct Record: Decodable {
        let seriesId: String?
        let hazard: String?
        let airSigmetType: String?
        let validTimeFrom: Int?
        let validTimeTo: Int?
        let altitudeHi1: Int?
        let altitudeHi2: Int?
        let altitudeLow1: Int?
        let altitudeLow2: Int?
        let movementDir: Int?
        let movementSpd: Int?
        let severity: Int?
        let coords: [Point]?
        struct Point: Decodable { let lat: Double; let lon: Double }
    }

    /// A wrapper whose `init` swallows a decode error, so one bad record is dropped rather than
    /// collapsing the whole array (the same trick `PlateGeoref` uses on its table).
    private struct Failable: Decodable {
        let record: Record?
        init(from decoder: Decoder) throws { record = try? Record(from: decoder) }
    }

    /// `decode` for a caller that does not need to tell "unreadable" from "none".
    static func cells(_ data: Data) -> [ConvectiveCell] { decode(data) ?? [] }

    /// nil = unreadable: not an array, or records none of which decode. A readable empty array is a
    /// real "none".
    static func decode(_ data: Data) -> [ConvectiveCell]? {
        guard let rows = try? JSONDecoder().decode([Failable].self, from: data) else { return nil }
        if !rows.isEmpty, !rows.contains(where: { $0.record != nil }) { return nil }
        var out: [ConvectiveCell] = []
        out.reserveCapacity(min(rows.count, ConvectiveFeed.maxRows))
        for row in rows.prefix(ConvectiveFeed.maxRows) {        // bounded (rule 2)
            if let c = cell(from: row.record) { out.append(c) }
        }
        return out
    }

    private static func cell(from r: Record?) -> ConvectiveCell? {
        guard let r else { return nil }
        // Convective only. The query asks for it, but a feed that starts returning icing under the same
        // parameter must not have its tops read as thunderstorm tops.
        guard (r.hazard ?? "").uppercased() == "CONVECTIVE" else { return nil }
        // No issue time means no way to age the motion vector, and an un-aged vector is the one thing
        // this alert must never extrapolate from. Drop it rather than guess at `Date()`.
        guard let from = r.validTimeFrom, let to = r.validTimeTo, to > from else { return nil }
        let ring = (r.coords ?? []).prefix(ConvectiveAlert.maxVertices)
            .map { Coord(lat: $0.lat, lon: $0.lon) }
        // A 2-point line is handled by the distance math but cannot be entered; fewer than 2 is nothing.
        guard ring.count >= 2 else { return nil }
        // Same rule as the CWA and warning parsers: an impossible vertex rejects the cell rather
        // than deforming its ring. See `ConvectiveAlert.isPlausible`.
        guard ring.allSatisfy(ConvectiveAlert.isPlausible) else { return nil }

        let series = r.seriesId ?? "?"
        // ⚠️ TOPS TAKE THE HIGHER OF THE PAIR, BASES THE LOWER. The feed carries two of each because a
        // SIGMET area can state different tops at different ends. Averaging them would invent a top that
        // is wrong at both ends and too low at one, and too low is the direction that stops the alert
        // firing — so the column is taken at its largest.
        let tops = [r.altitudeHi1, r.altitudeHi2].compactMap { $0 }.max().map(Double.init)
        let base = [r.altitudeLow1, r.altitudeLow2].compactMap { $0 }.min().map(Double.init)

        // A corrupt vector is no vector: "not reported" widens the alert, a wild one would misplace the cell.
        let moves = (r.movementDir.map { (0...360).contains($0) } ?? false)
            && (r.movementSpd.map { (0..<300).contains($0) } ?? false)

        return ConvectiveCell(
            id: "WST-\(series)",
            label: "Convective SIGMET \(series)",
            polygon: Array(ring),
            topsFtMSL: ConvectiveFeed.plausibleFt(tops),
            baseFtMSL: ConvectiveFeed.plausibleFt(base),
            observedAt: Date(timeIntervalSince1970: Double(from)),
            validUntil: Date(timeIntervalSince1970: Double(to)),
            severity: r.severity,
            // The feed copies the bulletin's own "MOV FROM ddd" into this field — verified against
            // `rawAirSigmet` across the live feed. See the warning on `ConvectiveCell.movingFromDeg`.
            movingFromDeg: moves ? r.movementDir.map(Double.init) : nil,
            motionKt: moves ? r.movementSpd.map(Double.init) : nil)
    }
}

/// Polls the three bulletin feeds while the alert is on and publishes a bounded snapshot plus the instant
/// it was fetched. Edge-triggered `sync(enabled:)` with exponential backoff, mirroring `TFRService`.
///
/// The refresh interval is 5 minutes rather than TFR's 30: Convective SIGMETs are reissued hourly but
/// SPECIAL issuances come at any time and are precisely the ones worth having early, and the payload is
/// small enough that asking often costs little.
///
/// The cells are published per bulletin, not merged: the caller merges them with the radar cells anyway,
/// and has the airplane's position to choose with when there are too many (`ConvectiveFeed.nearest`).
actor ConvectiveSigmetService {
    struct Config: Sendable {
        var refreshInterval: TimeInterval = 5 * 60
        var backoffBase: TimeInterval = 60
        /// Older than this and the snapshot is not worth showing at all on a cold start — every bulletin
        /// in it would be long past `expiredGraceMinutes`.
        var snapshotMaxAge: TimeInterval = 3 * 3600
        var cacheDirectory: URL? = nil
        var now: @Sendable () -> Date = { Date() }
    }

    static let attribution = "Convective SIGMETs: NOAA/NWS Aviation Weather Center. "
                           + "Not an official briefing."

    private let config: Config
    private let fetcher: ConvectiveFetching
    private let onUpdate: @Sendable ([ConvectiveCell], Date) -> Void
    private let onStatus: (@Sendable (ConvectiveStatus) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var failureStreak = 0
    private var didLoadCache = false
    private var held = Held()

    init(config: Config = Config(),
         fetcher: ConvectiveFetching = LiveConvectiveFetcher(),
         onUpdate: @escaping @Sendable ([ConvectiveCell], Date) -> Void,
         onStatus: (@Sendable (ConvectiveStatus) -> Void)? = nil) {
        self.config = config; self.fetcher = fetcher
        self.onUpdate = onUpdate; self.onStatus = onStatus
    }

    /// Single edge-triggered entry point — redundant calls are no-ops (no start/stop race).
    func sync(enabled: Bool) { enabled ? start() : stop() }

    /// Publish the saved set without polling. Reading a small file makes no heat, so a device too hot to
    /// poll still shows what it had, with its real age.
    func showSaved() { loadCacheOnce() }

    private func start() {
        guard pollTask == nil else { return }
        loadCacheOnce()
        onStatus?(.loading(since: held.at))
        pollTask = Task { [weak self] in await self?.loop() }
    }

    private func stop() {
        pollTask?.cancel(); pollTask = nil
        failureStreak = 0
        onStatus?(.idle)
    }

    private func loop() async {
        while !Task.isCancelled {
            let fetch = await fetcher.fetchActive()
            guard !Task.isCancelled else { return }
            let now = config.now()
            let missing = LiveConvectiveFetcher.sources.filter { fetch.cells[$0] == nil }
            if fetch.cells.isEmpty {
                // No feed answered. Nothing is known to have changed, so everything stays as it is.
                failureStreak += 1
                let why = LiveConvectiveFetcher.sources.compactMap { fetch.errors[$0] }.first ?? "feed error"
                onStatus?(.failed(since: held.at, reason: why))
            } else {
                // ⚠️ AN EMPTY RESULT IS PUBLISHED, UNLIKE TFRs. A feed that answers with nothing is the
                // common case on a quiet day and is real information: the banner must clear.
                failureStreak = missing.isEmpty ? 0 : failureStreak + 1
                held = Self.merge(fetch, into: held, now: now)
                // With no SIGMETs ever read the set has no honest age: `.distantPast` = unknown.
                onUpdate(held.all, held.at ?? .distantPast)
                saveCache(savedAt: now)
                onStatus?(missing.isEmpty ? .ok
                    : .partial(missing: missing.map(Self.name), since: held.completeAt))
            }
            try? await Task.sleep(nanoseconds: UInt64(delay(anyAnswered: !fetch.cells.isEmpty) * 1e9))
        }
    }

    /// A partial failure is retried early at first, but never slower than the normal refresh: the feeds
    /// that do answer must stay current while one is down.
    private func delay(anyAnswered: Bool) -> TimeInterval {
        guard failureStreak > 0 else { return config.refreshInterval }
        let backoff = config.backoffBase * pow(2, Double(min(failureStreak, 20) - 1))
        return min(backoff, anyAnswered ? config.refreshInterval : 15 * 60)
    }

    private static func name(_ s: ConvectiveSource) -> String {
        switch s {
        case .sigmet:  return "Convective SIGMETs"
        case .cwa:     return "Center Weather Advisories"
        case .warning: return "NWS storm warnings"
        case .radar:   return "radar storm cells"
        }
    }

    // MARK: carrying over a feed that failed

    struct Held: Sendable {
        var cells: [ConvectiveSource: [ConvectiveCell]] = [:]
        var readAt: [ConvectiveSource: Date] = [:]
        /// The last pass on which every feed answered.
        var completeAt: Date?

        var all: [ConvectiveCell] { LiveConvectiveFetcher.sources.flatMap { cells[$0] ?? [] } }
        /// The age of the set: its oldest feed. nil until the SIGMETs, the floor of the alert, were read.
        var at: Date? { readAt[.sigmet] == nil ? nil : readAt.values.min() }
    }

    /// Pure: each feed that answered replaces its own cells. One that failed keeps the bulletins it had
    /// until they lapse by their own terms — a storm warning must not vanish because one request timed
    /// out. The alert's grace after expiry applies here too, and it flags them as expired.
    static func merge(_ fetch: ConvectiveFetch, into old: Held, now: Date) -> Held {
        var out = old
        for source in LiveConvectiveFetcher.sources {           // bounded: 3 (rule 2)
            if let fresh = fetch.cells[source] {
                out.cells[source] = fresh
                out.readAt[source] = now
            } else {
                let grace = ConvectiveAlert.expiredGraceMinutes * 60
                out.cells[source] = old.cells[source]?.filter { now.timeIntervalSince($0.validUntil) <= grace }
            }
        }
        if LiveConvectiveFetcher.sources.allSatisfy({ fetch.cells[$0] != nil }) { out.completeAt = now }
        return out
    }

    // MARK: disk cache

    private struct Snapshot: Codable {
        let cells: [StoredCell]; let at: Date
        /// Absent in a cache written by an older build, whose cells were already merged.
        var savedAt: Date?
        var readAt: [String: Date]?
        var completeAt: Date?

        /// A flat mirror of `ConvectiveCell` rather than making the alert's own type `Codable`: the cache
        /// format then cannot be changed by accident when a field is added to the alert.
        struct StoredCell: Codable {
            let id: String, label: String
            let polygon: [Coord]
            let topsFtMSL: Double?, baseFtMSL: Double?
            let observedAt: Date, validUntil: Date
            let severity: Int?
            let movingFromDeg: Double?, motionKt: Double?
            /// Defaulted on DECODE, not just on encode: a snapshot written by an earlier build has no
            /// such key, and a non-optional here would make every one of those caches undecodable —
            /// which on a cold start means no banner at all until the first live fetch lands.
            let source: ConvectiveSource?
            let dismissOverride: String?

            init(_ c: ConvectiveCell) {
                id = c.id; label = c.label; polygon = c.polygon
                topsFtMSL = c.topsFtMSL; baseFtMSL = c.baseFtMSL
                observedAt = c.observedAt; validUntil = c.validUntil
                severity = c.severity
                movingFromDeg = c.movingFromDeg; motionKt = c.motionKt
                source = c.source; dismissOverride = c.dismissOverride
            }
            var cell: ConvectiveCell {
                ConvectiveCell(id: id, label: label, polygon: polygon,
                               topsFtMSL: ConvectiveFeed.plausibleFt(topsFtMSL),
                               baseFtMSL: ConvectiveFeed.plausibleFt(baseFtMSL), observedAt: observedAt, validUntil: validUntil,
                               severity: severity, movingFromDeg: movingFromDeg, motionKt: motionKt,
                               source: source ?? .sigmet, dismissOverride: dismissOverride)
            }
        }
    }

    private var cacheURL: URL? {
        let base = config.cacheDirectory
            ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: true))
        return base?.appendingPathComponent("convective_snapshot.json")
    }

    private func loadCacheOnce() {
        guard !didLoadCache else { return }
        didLoadCache = true
        guard let url = cacheURL, let d = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: d),
              config.now().timeIntervalSince(snap.savedAt ?? snap.at) < config.snapshotMaxAge, !snap.cells.isEmpty
        else { return }
        held.cells = Dictionary(grouping: snap.cells.map(\.cell), by: \.source)
        if let times = snap.readAt {
            for (k, v) in times { if let s = ConvectiveSource(rawValue: k) { held.readAt[s] = v } }
        } else {
            for s in LiveConvectiveFetcher.sources { held.readAt[s] = snap.at }
        }
        held.completeAt = snap.completeAt
        onUpdate(held.all, held.at ?? .distantPast)
    }

    private func saveCache(savedAt: Date) {
        let times = Dictionary(uniqueKeysWithValues: held.readAt.map { ($0.key.rawValue, $0.value) })
        let snap = Snapshot(cells: held.all.map(Snapshot.StoredCell.init), at: held.at ?? savedAt,
                            savedAt: savedAt, readAt: times, completeAt: held.completeAt)
        guard let url = cacheURL, let d = try? JSONEncoder().encode(snap) else { return }
        try? d.write(to: url, options: .atomic)
    }
}
