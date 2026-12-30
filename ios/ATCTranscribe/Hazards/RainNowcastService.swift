import Foundation

/// Fetches MRMS low-level reflectivity, measures the echo motion, and answers `RainNowcast` questions
/// for ownship (polled) and for any point the pilot taps (on demand).
///
/// # Data
///
/// `ReflectivityAtLowestAltitude_00.50`: the mosaic's lowest-beam reflectivity, i.e. the rain closest to
/// the ground, in dBZ, every 2 minutes, ~1 MB per CONUS frame (measured 2026-11-14). The composite
/// (`MergedReflectivityQCComposite`) was rejected: it is 30% larger and reports the strongest echo in the
/// column, which includes virga that never reaches the airport.
///
/// One answer needs two frames ~10 minutes apart over the SAME window — `fieldMotion` refuses windows of
/// different geometry — so windows are decoded around a centre snapped to a 0.25° grid and cached by
/// (frame, centre). Ownship keeps its centre until it leaves the window's inner box; on each refresh the previous
/// newest frame is already in the cache, so steady-state cost is one frame per refresh: ~14 MB/hour,
/// or ~28 MB/hour with a card open on a point outside that window.
///
/// NASA/JPL Power-of-Ten: the cache is a fixed-size ring (`maxCachedWindows`), the frame list is capped by
/// the fetcher, the poll loop is the same cancellable, backed-off loop as `MRMSEchoTopService`, every
/// network or decode failure becomes a reason string rather than a silent `try?`, and there are at least
/// two assertions per function.
actor RainNowcastService {

    struct Config: Sendable {
        var product = "ReflectivityAtLowestAltitude_00.50"
        var refreshInterval: TimeInterval = 5 * 60
        var backoffBase: TimeInterval = 60
        var maxBackoff: TimeInterval = 15 * 60
        /// ±1.5° covers an hour of upstream travel at ~65 kt from anywhere in the inner 0.3°.
        var halfSpanDeg = 1.5
        /// Centres snap to this grid so two requests for nearby points share windows.
        var snapDeg = 0.25
        /// A point this far (degrees, each axis) from a cached window's centre can reuse it.
        var reuseMarginDeg = 0.3
        var maxFrameAge: TimeInterval = 20 * 60
        /// The motion baseline: the frame closest to `idealGap` older than the newest, within the
        /// `RadarCellFinder` 7–20 minute acceptance band.
        var idealGap: TimeInterval = 10 * 60
        var motionConfig: RadarCellFinder.Config = {
            var c = RadarCellFinder.Config()
            c.minFrameGapSeconds = 7 * 60
            c.maxFrameGapSeconds = 16 * 60
            return c
        }()
        var fetcher: MRMSFetching = LiveMRMSFetcher(lookBack: 18 * 60, maxFrames: 10,
                                                     label: "MRMS reflectivity")
        init() {
            assert(halfSpanDeg > 0 && snapDeg > 0, "positive window and snap")
            assert(refreshInterval >= 60, "no faster than MRMS publishes")
        }
    }

    static let attribution = "Rain nowcast from NOAA/NWS MRMS radar, extrapolated. "
                           + "Not an official forecast."
    /// Two places polled every 5 minutes, each needing its frames from now, 5 and 10 minutes ago, plus
    /// the older baselines from start-up. At 6, and even at 8, a baseline was dropped just before it was
    /// used and every poll downloaded two frames.
    static let maxCachedWindows = 10

    /// One decoded window, tagged with the frame it came from and the centre it was cut around.
    private struct Cached {
        let frameURL: URL
        let centre: Coord
        let at: Date
        let window: Grib2Decoder.Window
    }

    /// What a request resolves to before the forecast runs.
    struct Snapshot: Sendable {
        let window: Grib2Decoder.Window
        let frameAt: Date
        let motion: RadarCellFinder.FieldMotion?
        let centre: Coord
    }

    private let config: Config
    private let now: @Sendable () -> Date
    private let onOwnship: @Sendable (RainNowcast.Result) -> Void

    private var cache: [Cached] = []
    private var cacheNext = 0
    private var pollTask: Task<Void, Never>?
    private var failureStreak = 0
    private var ownship: Coord?
    private var ownshipCentre: Coord?

    init(config: Config = Config(),
         now: @escaping @Sendable () -> Date = { Date() },
         onOwnship: @escaping @Sendable (RainNowcast.Result) -> Void) {
        assert(config.halfSpanDeg > config.reuseMarginDeg, "reuse margin must sit inside the window")
        assert(config.refreshInterval > 0, "positive refresh")
        self.config = config
        self.now = now
        self.onOwnship = onOwnship
        cache.reserveCapacity(Self.maxCachedWindows)
    }

    // MARK: Ownship polling

    /// Edge-triggered like every other poller here; redundant calls are no-ops.
    func sync(enabled: Bool) {
        assert(config.refreshInterval >= 60, "refresh no faster than MRMS publishes")
        assert(config.backoffBase > 0, "positive backoff")
        if enabled, pollTask == nil {
            pollTask = Task { [weak self] in await self?.loop() }
        } else if !enabled, let t = pollTask {
            t.cancel()
            pollTask = nil
            failureStreak = 0
            ownshipCentre = nil
        }
    }

    /// Cheap and idempotent. The window stays put until the aircraft leaves its inner box.
    func setOwnship(_ coord: Coord?) {
        assert(config.reuseMarginDeg > 0, "positive reuse margin")
        assert(coord.map { $0.lat.isFinite && $0.lon.isFinite } ?? true, "finite position")
        ownship = coord
        guard let coord, let c = ownshipCentre else { return }
        if !near(c, coord) { ownshipCentre = nil }
    }

    private func loop() async {
        assert(config.maxBackoff >= config.backoffBase, "backoff cap above base")
        assert(config.refreshInterval > 0, "positive refresh")
        while !Task.isCancelled {
            guard let here = ownship else {
                onOwnship(.unavailable("Waiting for a position"))
                try? await Task.sleep(nanoseconds: UInt64(30 * 1e9))     // cancellation ends the loop
                continue
            }
            let result = await forecastOwnship(here)
            guard !Task.isCancelled else { return }
            onOwnship(result)
            let failed: Bool
            if case .unavailable = result.status, result.frameAt == nil, RainNowcast.isCovered(here) {
                failed = true
            } else {
                failed = false
            }
            failureStreak = failed ? failureStreak + 1 : 0
            let backoff = min(config.backoffBase * pow(2, Double(max(0, failureStreak - 1))),
                              config.maxBackoff)
            let wait = failed ? backoff : config.refreshInterval
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))           // cancellation ends the loop
        }
    }

    private func forecastOwnship(_ here: Coord) async -> RainNowcast.Result {
        assert(here.lat.isFinite && here.lon.isFinite, "finite ownship")
        assert(config.snapDeg > 0, "positive snap")
        guard RainNowcast.isCovered(here) else {
            return .unavailable("Rain nowcast covers the contiguous US only")
        }
        let centre = ownshipCentre.flatMap { near($0, here) ? $0 : nil } ?? snap(here)
        ownshipCentre = centre
        return await forecast(at: here, centre: centre)
    }

    // MARK: On-demand

    /// The next hour at any point. Reuses a cached window whose centre is near enough, so reopening the
    /// card or tapping around one area costs nothing after the first fetch.
    func nowcast(at point: Coord) async -> RainNowcast.Result {
        assert(point.lat.isFinite && point.lon.isFinite, "finite point")
        assert(config.reuseMarginDeg > 0, "positive reuse margin")
        guard RainNowcast.isCovered(point) else {
            return .unavailable("Rain nowcast covers the contiguous US only")
        }
        let reusable = cache.first { near($0.centre, point) }?.centre
        return await forecast(at: point, centre: reusable ?? snap(point))
    }

    private func forecast(at point: Coord, centre: Coord) async -> RainNowcast.Result {
        assert(near(centre, point), "point inside the window's inner box")
        assert(config.maxFrameAge > 0, "positive frame age limit")
        do {
            let s = try await snapshot(centre: centre)
            return RainNowcast.forecast(window: s.window, frameAt: s.frameAt, motion: s.motion,
                                        at: point, now: now())
        } catch let e as NowcastError {
            return .unavailable(e.reason)
        } catch {
            return .unavailable("Radar unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: Frames

    struct NowcastError: Error, Equatable {
        let reason: String
    }

    /// Newest frame plus, when one exists, a baseline frame ~`idealGap` older, both cut around `centre`.
    func snapshot(centre: Coord) async throws -> Snapshot {
        assert(centre.lat.isFinite && centre.lon.isFinite, "finite centre")
        assert(config.idealGap > 0, "positive baseline gap")
        let frames = try await config.fetcher.latestFrames(product: config.product)
        guard let newest = frames.max(by: { $0.at < $1.at }) else {
            throw NowcastError(reason: "No radar frames published")
        }
        guard now().timeIntervalSince(newest.at) <= config.maxFrameAge else {
            throw NowcastError(reason: "Radar is out of date")
        }
        let current = try await window(newest, centre: centre)
        var motion: RadarCellFinder.FieldMotion?
        if let ref = baseline(frames, newest: newest) {
            // A failed baseline is not a failed forecast: it degrades to persistence, which the result
            // reports as `.persistence` and the card words as "no clear echo motion". Not silent.
            do {
                let previous = try await window(ref, centre: centre)
                motion = Self.trackedMotion(current: current, at: newest.at, previous: previous,
                                            previousAt: ref.at, config: config.motionConfig)
            } catch {
                motion = nil
            }
        }
        return Snapshot(window: current, frameAt: newest.at, motion: motion, centre: centre)
    }

    /// Reflectivity thresholds to track on, strongest first.
    ///
    /// ⚠️ 20 dBZ ALONE IS REFUSED ON ORDINARY RAIN. Measured on live frames (2026-11-14, TX/OK panhandle,
    /// three windows): at 20 dBZ a widespread field overlaps itself under almost every shift, so the
    /// correlation peak is flat (sharpness 1.37–1.46, under the 1.8 gate) and every point fell back to
    /// persistence. The same frames at 30 dBZ gave the SAME vector (from 206–226° at 20–21 kt, within
    /// 8° of the 20 dBZ argmax) with sharpness 2.7–3.0, because the heavier cores are distinct shapes.
    /// So the gates are kept and the mask is tightened instead; 20 dBZ is the last resort for a field
    /// that is light everywhere.
    static let trackingThresholds: [Float] = [30, 25, 20]

    static func trackedMotion(current: Grib2Decoder.Window, at: Date,
                              previous: Grib2Decoder.Window, previousAt: Date,
                              config: RadarCellFinder.Config) -> RadarCellFinder.FieldMotion? {
        assert(!trackingThresholds.isEmpty, "at least one threshold")
        assert(at > previousAt, "current frame is the newer one")
        for thr in trackingThresholds {                                  // bounded: three thresholds (rule 2)
            if let m = RadarCellFinder.fieldMotion(current: current, currentAt: at,
                                                   previous: previous, previousAt: previousAt,
                                                   config: config, isEcho: { RainNowcast.isReading($0) && $0 >= thr }) {
                return m
            }
        }
        return nil
    }

    /// The listed frame closest to `idealGap` before `newest`, inside the motion acceptance band.
    func baseline(_ frames: [MRMSFrame], newest: MRMSFrame) -> MRMSFrame? {
        assert(frames.count <= 64, "frame list capped by the fetcher")
        assert(config.motionConfig.minFrameGapSeconds < config.motionConfig.maxFrameGapSeconds, "band")
        let band = config.motionConfig.minFrameGapSeconds...config.motionConfig.maxFrameGapSeconds
        var best: MRMSFrame?
        var bestErr = TimeInterval.greatestFiniteMagnitude
        for f in frames {                                                // bounded by the fetcher cap (rule 2)
            let gap = newest.at.timeIntervalSince(f.at)
            guard band.contains(gap) else { continue }
            let err = abs(gap - config.idealGap)
            if err < bestErr { best = f; bestErr = err }
        }
        return best
    }

    private func window(_ frame: MRMSFrame, centre: Coord) async throws -> Grib2Decoder.Window {
        assert(config.halfSpanDeg > 0, "positive window")
        assert(Self.maxCachedWindows > 0, "a cache with room")
        if let hit = cache.first(where: { $0.frameURL == frame.url && $0.centre == centre }) {
            return hit.window
        }
        let data = try await config.fetcher.frame(frame)
        let half = config.halfSpanDeg
        // Widen in longitude so the window reaches as far EAST-WEST in miles as north-south: at 49° N a
        // degree of longitude is only 39 NM, and the westerlies are what bring the rain.
        let lonHalf = half / max(0.5, cos(centre.lat * .pi / 180))
        let latRange = max(-90, centre.lat - half)...min(90, centre.lat + half)
        let lonRange = max(-180, centre.lon - lonHalf)...min(180, centre.lon + lonHalf)
        // Inflate + PNG-row decode off the actor: ~100 ms, and `setOwnship` should not wait for it.
        let decoded: Grib2Decoder.Window? = await Task.detached(priority: .utility) {
            guard let grib = Gunzip.isGzip(data) ? Gunzip.inflate(data) : data else { return nil }
            return Grib2Decoder.windows(from: grib, latRange: latRange, lonRange: lonRange).first
        }.value
        guard let decoded else { throw NowcastError(reason: "Radar frame could not be decoded") }
        store(Cached(frameURL: frame.url, centre: centre, at: frame.at, window: decoded))
        return decoded
    }

    /// Fixed-size ring: never grows past `maxCachedWindows` (rule 3).
    private func store(_ entry: Cached) {
        assert(cacheNext >= 0 && cacheNext < Self.maxCachedWindows, "ring cursor in range")
        assert(cache.count <= Self.maxCachedWindows, "ring never grows past its cap")
        if cache.count < Self.maxCachedWindows {
            cache.append(entry)
        } else {
            cache[cacheNext] = entry
        }
        cacheNext = (cacheNext + 1) % Self.maxCachedWindows
    }

    var cachedWindowCount: Int { cache.count }

    // MARK: Geometry

    func snap(_ c: Coord) -> Coord {
        assert(config.snapDeg > 0, "positive snap")
        assert(c.lat.isFinite && c.lon.isFinite, "finite coordinate")
        let s = config.snapDeg
        return Coord(lat: (c.lat / s).rounded() * s, lon: (c.lon / s).rounded() * s)
    }

    private func near(_ centre: Coord, _ p: Coord) -> Bool {
        assert(config.reuseMarginDeg > 0, "positive margin")
        assert(config.reuseMarginDeg >= config.snapDeg / 2, "a snapped centre is always near its point")
        return abs(centre.lat - p.lat) <= config.reuseMarginDeg
            && abs(centre.lon - p.lon) <= config.reuseMarginDeg
    }
}
