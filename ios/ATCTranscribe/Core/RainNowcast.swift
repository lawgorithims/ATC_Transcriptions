import Foundation

/// "When will it rain *here*, in the next hour?" — read off the radar, not a probability.
///
/// # How
///
/// The latest MRMS reflectivity frame and one ~10 minutes older give a single motion vector for the
/// echo field (`RadarCellFinder.fieldMotion`, run with a reflectivity mask). For each minute of the next
/// hour this traces BACK along that vector from the target to the point the rain arriving then is over
/// now (semi-Lagrangian persistence: the pattern moves, it does not grow or decay), and reads the radar in
/// a disc around that point. The disc widens with the distance traced, because the vector is uncertain
/// and the field deforms; a wider disc smears a sharp edge into a gradual one rather than placing it
/// confidently in the wrong minute.
///
/// A minute counts as **rain** when at least `minRainCoverage` of the disc's covered area is ≥ 20 dBZ. Start and stop need a short run of agreeing minutes (hysteresis), so a
/// ragged edge does not produce a start time that jumps about on every refresh.
///
/// # What it cannot do
///
/// It cannot see rain that has not formed yet, so a developing afternoon shower reads as "no rain" until
/// the radar shows it. When no vector can be measured (a stationary or reorganising field) it falls back
/// to plain persistence at the target and gives NO start or stop time — a time would be invented — but
/// does report how far away the nearest rain is (`nearbyRainNm`).
///
/// Pure: no network, no clock, no actor — every input is a parameter.
///
/// NASA/JPL Power-of-Ten: no recursion; every loop is bounded by `horizonMin`, the window, or
/// `maxDiscSpan`; the histogram used for the percentile is a fixed 81-bin array; at least two assertions
/// per function; network-borne inputs are validated with `guard` and degrade to `.unavailable`.
enum RainNowcast {

    // MARK: Constants (each loop below is bounded by one of these — rule 2)

    /// Minutes ahead, inclusive of "now" as minute 0.
    static let horizonMin = 60
    /// Light rain. Below this MRMS is mostly drizzle, virga reaching the lowest beam, and clutter.
    static let rainDBZ: Float = 20
    /// MRMS codes "no radar coverage" as −999 and "covered, no echo" as −99 (measured on a live
    /// `ReflectivityAtLowestAltitude` frame, 2026-11-14). Anything at or below this is NOT dry, it is
    /// unknown.
    static let noCoverageDBZ: Float = -500
    /// Giant hail reads about 75. Anything over this is not a measurement.
    static let maxDBZ: Float = 100
    /// Disc radius at zero displacement: a mile of slop for the grid and the beam.
    static let baseRadiusNm = 1.0
    /// With no measured vector: a fixed disc. Growing it with time would turn nearby rain into a start
    /// time that nothing measured (seen on live data: "starts in ~5 min" with no motion at all).
    static let persistenceRadiusNm = 2.0
    /// How far to look for the nearest rain, for the "rain N NM away" line.
    static let nearbySearchNm = 30.0
    /// Search half-span cap in cells: 30 NM at 0.01° ≈ 50 rows, ≈ 78 columns at 50° N.
    static let maxNearbySpan = 90
    static let maxRadiusNm = 15.0
    /// Disc half-span cap in grid cells, either axis: 15 NM at 0.01° ≈ 25 cells at 40° N longitude.
    static let maxDiscSpan = 40
    /// Fraction of the disc that must have radar coverage for the minute to count as known.
    static let minKnownFraction = 0.5
    /// Fraction of the covered disc that must be ≥ `rainDBZ` for the minute to be rain. Slightly under
    /// half, so a line of showers narrower than the widened disc still reads as rain at long lead times.
    static let minRainCoverage = 0.4
    /// Disc growth per NM traced upstream. Smaller than `ConvectiveAlert.radarDriftErrorFraction` (0.40),
    /// which is an avoidance buffer: here a wider disc does not make the answer safer, it smears a 6 NM
    /// line of showers below `minRainCoverage` and the forecast goes silent about rain that is coming.
    static let driftFraction = 0.2
    /// Consecutive rain minutes to call a start; consecutive dry minutes to call a stop.
    static let startRunMin = 2
    static let stopRunMin = 3
    /// A frame older than this is not a nowcast any more.
    static let maxFrameAgeMin = 20.0
    /// An answer older than this is not shown. Just over the 5-minute refresh, so a slow fetch does not blink.
    static let maxResultAgeMin = 7.0
    /// The intensity shown for a minute: this percentile of the covered disc.
    static let displayPercentile = 0.75
    /// Histogram bins: 0…80 dBZ in 1 dB steps; everything below 0 (incl. −99 "no echo") lands in bin 0.
    static let histogramBins = 81

    /// MRMS CONUS grid extent (20–55° N, 130–60° W).
    static let domainLat: ClosedRange<Double> = 20.0...55.0
    static let domainLon: ClosedRange<Double> = -130.0...(-60.0)

    // MARK: Types

    enum Band: Int, Comparable, Sendable {
        case none, light, moderate, heavy, intense

        init(dbz: Float) {
            assert(!dbz.isNaN, "classify a real reflectivity")
            assert(RainNowcast.rainDBZ > 0, "rain threshold positive")
            switch dbz {
            case ..<RainNowcast.rainDBZ: self = .none
            case ..<30: self = .light
            case ..<40: self = .moderate
            case ..<50: self = .heavy
            default: self = .intense
            }
        }

        /// "Precipitation", never "rain": reflectivity does not say which, and light rain at or below
        /// freezing would read as freezing rain.
        var label: String {
            switch self {
            case .none: return "No precipitation"
            case .light: return "Light precipitation"
            case .moderate: return "Moderate precipitation"
            case .heavy: return "Heavy precipitation"
            case .intense: return "Intense precipitation"
            }
        }

        var word: String {
            switch self {
            case .none: return "none"
            case .light: return "light"
            case .moderate: return "moderate"
            case .heavy: return "heavy"
            case .intense: return "intense"
            }
        }

        static func < (a: Band, b: Band) -> Bool {
            assert(a.rawValue >= 0 && b.rawValue >= 0, "bands are non-negative")
            assert(Band.intense.rawValue == 4, "band order is the ordering")
            return a.rawValue < b.rawValue
        }
    }

    struct Sample: Sendable, Equatable {
        /// Minutes from `now`, 0…`horizonMin`.
        let minute: Int
        /// `displayPercentile` reflectivity of the covered disc; NaN when the minute is unknown.
        let dbz: Float
        /// Fraction of the covered disc ≥ `rainDBZ`.
        let coverage: Double
        /// Enough of the disc had radar coverage to say anything.
        let known: Bool

        var isRain: Bool { known && coverage >= RainNowcast.minRainCoverage }
        var band: Band { isRain ? Band(dbz: dbz) : .none }
    }

    enum Status: Sendable, Equatable {
        /// Raining at minute 0; `endsInMin` nil means it continues past the horizon, or past the minutes
        /// the radar covers.
        case rainingNow(endsInMin: Int?)
        case starts(inMin: Int, endsInMin: Int?)
        case noneNextHour
        case unavailable(String)
    }

    enum Confidence: Sendable, Equatable {
        /// Advected along a measured motion vector.
        case tracked
        /// No usable vector: persistence around the target with a widening disc.
        case persistence
    }

    struct Result: Sendable, Equatable {
        let status: Status
        let samples: [Sample]
        /// Strongest band between the start and the stop (or the horizon).
        let peak: Band
        let frameAt: Date?
        let motion: RadarCellFinder.FieldMotion?
        let confidence: Confidence
        /// Distance from the target to the nearest ≥ 20 dBZ echo now, within `nearbySearchNm`.
        var nearbyRainNm: Double? = nil
        /// The time minute 0 refers to. Nil only when there is no forecast.
        var computedAt: Date? = nil

        /// Some of the hour has no radar coverage.
        var hasUnknownMinutes: Bool { samples.contains { !$0.known } }

        static func unavailable(_ reason: String, frameAt: Date? = nil) -> Result {
            assert(!reason.isEmpty, "say why")
            assert(reason.count < 120, "a reason fits a card row")
            return Result(status: .unavailable(reason), samples: [], peak: .none,
                   frameAt: frameAt, motion: nil, confidence: .persistence)
        }
    }

    // MARK: Entry point

    static func isCovered(_ c: Coord) -> Bool {
        assert(domainLat.lowerBound < domainLat.upperBound, "domain latitude ordered")
        assert(domainLon.lowerBound < domainLon.upperBound, "domain longitude ordered")
        return c.lat.isFinite && c.lon.isFinite && domainLat.contains(c.lat) && domainLon.contains(c.lon)
    }

    /// The next hour at `target`, from one decoded reflectivity window observed at `frameAt`.
    static func forecast(window w: Grib2Decoder.Window, frameAt: Date,
                         motion: RadarCellFinder.FieldMotion?, at target: Coord, now: Date) -> Result {
        assert(horizonMin > 0 && startRunMin > 0 && stopRunMin > 0, "positive horizon and runs")
        assert(histogramBins > 1, "a histogram needs bins")
        guard isCovered(target) else {
            return .unavailable("Rain nowcast covers the contiguous US only")
        }
        guard w.ni > 1, w.nj > 1, w.dLat > 0, w.dLon > 0, w.values.count == w.ni * w.nj else {
            return .unavailable("Radar frame could not be read", frameAt: frameAt)
        }
        let ageMin = now.timeIntervalSince(frameAt) / 60
        guard ageMin.isFinite, ageMin > -2, ageMin <= maxFrameAgeMin else {
            return .unavailable("Radar is out of date", frameAt: frameAt)
        }
        let tracked = motion.map { $0.motionKt > 0 && $0.motionKt.isFinite } ?? false
        var samples: [Sample] = []
        samples.reserveCapacity(horizonMin + 1)
        var histogram = [Int](repeating: 0, count: histogramBins)       // allocated once (rule 3)
        for minute in 0...horizonMin {                                   // bounded (rule 2)
            let lead = max(0, ageMin) + Double(minute)
            let probe = backtrace(target, motion: tracked ? motion : nil, leadMin: lead)
            samples.append(sampleDisc(w, at: probe.point, radiusNm: probe.radiusNm,
                                      minute: minute, histogram: &histogram))
        }
        assert(samples.count == horizonMin + 1, "one sample per minute")
        guard samples.contains(where: { $0.known }) else {
            return .unavailable("No radar coverage here", frameAt: frameAt)
        }
        let status = classify(samples)
        return Result(status: status, samples: samples, peak: peakBand(samples, status),
                      frameAt: frameAt, motion: tracked ? motion : nil,
                      confidence: tracked ? .tracked : .persistence,
                      nearbyRainNm: nearestRainNm(w, from: target), computedAt: now)
    }

    /// `r` restated for `now`: the minutes that have passed are dropped, so "~8 min" counts down between
    /// refreshes. Nil once it is older than `maxResultAgeMin`. A result with no forecast is unchanged.
    static func aged(_ r: Result, now: Date) -> Result? {
        assert(r.samples.count <= horizonMin + 1, "one hour of samples")
        assert(maxResultAgeMin > 0 && maxResultAgeMin < Double(horizonMin), "expires inside the hour")
        guard let at = r.computedAt, !r.samples.isEmpty else { return r }
        let elapsedMin = max(0, now.timeIntervalSince(at) / 60)
        guard elapsedMin <= maxResultAgeMin else { return nil }
        let k = Int(elapsedMin)
        guard k > 0, k < r.samples.count else { return r }
        let left = r.samples.dropFirst(k).map {                           // bounded by the hour (rule 2)
            Sample(minute: $0.minute - k, dbz: $0.dbz, coverage: $0.coverage, known: $0.known)
        }
        let status = classify(left)
        return Result(status: status, samples: left, peak: peakBand(left, status), frameAt: r.frameAt,
                      motion: r.motion, confidence: r.confidence, nearbyRainNm: r.nearbyRainNm,
                      computedAt: at.addingTimeInterval(Double(k) * 60))
    }

    /// What the banner shows at `now`: a start still ahead and within `leadMin`, or nothing.
    static func banner(_ r: Result, now: Date, leadMin: Int) -> Result? {
        assert(leadMin > 0, "positive lead")
        assert(leadMin <= horizonMin, "lead inside the hour")
        guard let live = aged(r, now: now), case let .starts(inMin, _) = live.status,
              inMin > 0, inMin <= leadMin else { return nil }
        return live
    }

    // MARK: Steps

    /// Where the rain reaching `target` after `leadMin` minutes is now, and how wide to look.
    static func backtrace(_ target: Coord, motion: RadarCellFinder.FieldMotion?,
                          leadMin: Double) -> (point: Coord, radiusNm: Double) {
        assert(leadMin >= 0, "time runs forward")
        assert(leadMin.isFinite, "finite lead time")
        guard let motion, motion.motionKt > 0 else {
            return (target, persistenceRadiusNm)
        }
        // The field moves FROM `movingFromDeg`, so the rain that arrives later is upstream, in that direction.
        let distNm = motion.motionKt * leadMin / 60
        let upstream = Geo.point(from: target, bearingDeg: motion.movingFromDeg, distanceNm: distNm)
        let r = baseRadiusNm + driftFraction * distNm
        return (upstream, min(maxRadiusNm, r))
    }

    /// Radar saw this point. A value above anything radar can measure is a damaged frame: it says
    /// nothing about rain, and would crash the conversion to a histogram bin.
    static func isReading(_ v: Float) -> Bool { v.isFinite && v > noCoverageDBZ && v <= maxDBZ }

    /// Read the window in a disc. Points off the window or without coverage count as unknown.
    static func sampleDisc(_ w: Grib2Decoder.Window, at c: Coord, radiusNm: Double,
                           minute: Int, histogram: inout [Int]) -> Sample {
        assert(radiusNm > 0 && radiusNm <= maxRadiusNm, "disc radius in range")
        assert(histogram.count == histogramBins, "histogram sized once by the caller")
        for b in 0..<histogramBins { histogram[b] = 0 }                  // bounded (rule 2)
        let nmPerRow = w.dLat * 60
        let nmPerCol = w.dLon * 60 * max(0.05, cos(c.lat * .pi / 180))
        let rj = min(maxDiscSpan, Int((radiusNm / nmPerRow).rounded(.up)))
        let ri = min(maxDiscSpan, Int((radiusNm / nmPerCol).rounded(.up)))
        let cj = Int(((c.lat - w.minLat) / w.dLat).rounded())
        let ci = Int(((c.lon - w.minLon) / w.dLon).rounded())
        var inDisc = 0, valid = 0, wet = 0
        for dj in -rj...rj {                                             // bounded by maxDiscSpan (rule 2)
            for di in -ri...ri {                                         // bounded by maxDiscSpan (rule 2)
                let y = Double(dj) * nmPerRow, x = Double(di) * nmPerCol
                guard x * x + y * y <= radiusNm * radiusNm else { continue }
                inDisc += 1
                let j = cj + dj, i = ci + di
                guard j >= 0, j < w.nj, i >= 0, i < w.ni else { continue }
                let v = w.values[j * w.ni + i]
                guard isReading(v) else { continue }
                valid += 1
                if v >= rainDBZ { wet += 1 }
                histogram[min(histogramBins - 1, max(0, Int(v)))] += 1
            }
        }
        assert(valid <= inDisc && wet <= valid, "counts nest")
        let known = inDisc > 0 && Double(valid) >= minKnownFraction * Double(inDisc)
        guard known, valid > 0 else { return Sample(minute: minute, dbz: .nan, coverage: 0, known: false) }
        return Sample(minute: minute, dbz: percentile(histogram, total: valid, p: displayPercentile),
                      coverage: Double(wet) / Double(valid), known: true)
    }

    /// Distance to the nearest rain echo within `nearbySearchNm`, or nil.
    static func nearestRainNm(_ w: Grib2Decoder.Window, from c: Coord) -> Double? {
        assert(nearbySearchNm > 0, "positive search radius")
        assert(w.dLat > 0 && w.dLon > 0, "positive grid steps")
        let nmPerRow = w.dLat * 60
        let nmPerCol = w.dLon * 60 * max(0.05, cos(c.lat * .pi / 180))
        let rj = min(maxNearbySpan, Int((nearbySearchNm / nmPerRow).rounded(.up)))
        let ri = min(maxNearbySpan, Int((nearbySearchNm / nmPerCol).rounded(.up)))
        let cj = Int(((c.lat - w.minLat) / w.dLat).rounded())
        let ci = Int(((c.lon - w.minLon) / w.dLon).rounded())
        var best = Double.greatestFiniteMagnitude
        for dj in -rj...rj {                                             // bounded by maxNearbySpan (rule 2)
            let j = cj + dj
            guard j >= 0, j < w.nj else { continue }
            for di in -ri...ri {                                         // bounded by maxNearbySpan (rule 2)
                let i = ci + di
                guard i >= 0, i < w.ni else { continue }
                let v = w.values[j * w.ni + i]
                guard isReading(v), v >= rainDBZ else { continue }
                let y = Double(dj) * nmPerRow, x = Double(di) * nmPerCol
                best = min(best, (x * x + y * y).squareRoot())
            }
        }
        return best <= nearbySearchNm ? best : nil
    }

    /// The `p` percentile of a 1-dB histogram, as the bin's lower edge.
    static func percentile(_ histogram: [Int], total: Int, p: Double) -> Float {
        assert(total > 0, "percentile of an empty disc")
        assert(p > 0 && p <= 1, "percentile in (0, 1]")
        let target = Int((Double(total) * p).rounded(.up))
        var running = 0
        for b in 0..<min(histogram.count, histogramBins) {               // bounded (rule 2)
            running += histogram[b]
            if running >= target { return Float(b) }
        }
        return Float(histogramBins - 1)
    }

    /// Start and stop from the per-minute rain flags, with hysteresis. An unknown minute is not a dry one:
    /// it gives no stop time, and an hour with any is never called dry.
    static func classify(_ samples: [Sample]) -> Status {
        assert(samples.count <= horizonMin + 1, "one hour of samples")
        assert(startRunMin >= 1 && stopRunMin >= 1, "runs at least one minute")
        let rain = samples.map(\.isRain)
        guard let start = firstRun(rain, of: true, length: startRunMin, from: 0) else {
            // Rain only at minute 0 and then dry is a shower already ending: still "raining now".
            if rain.first == true {
                let dry = firstRun(rain, of: false, length: stopRunMin, from: 1) ?? 1
                return .rainingNow(endsInMin: knownStop(samples, dry))
            }
            guard let gap = samples.firstIndex(where: { !$0.known }) else { return .noneNextHour }
            return .unavailable(RainNowcastText.dryUntilCoverageEnds(lastKnownMin: gap - 1))
        }
        let stop = firstRun(rain, of: false, length: stopRunMin, from: start + 1)
            .flatMap { knownStop(samples, $0) }
        return start == 0 ? .rainingNow(endsInMin: stop) : .starts(inMin: start, endsInMin: stop)
    }

    /// `stop` when the dry run beginning there was seen on radar, nil when any of it is unknown.
    static func knownStop(_ samples: [Sample], _ stop: Int) -> Int? {
        assert(stop >= 0, "stop inside the hour")
        assert(stopRunMin >= 1, "a run is at least one minute")
        return samples.dropFirst(stop).prefix(stopRunMin).allSatisfy(\.known) ? stop : nil
    }

    /// First index ≥ `from` that begins `length` consecutive values equal to `of`. A run cut off by the
    /// end of the hour still counts once it reaches the last sample — the horizon is not dry weather.
    static func firstRun(_ flags: [Bool], of value: Bool, length: Int, from: Int) -> Int? {
        assert(length >= 1, "a run is at least one long")
        assert(from >= 0, "start inside the array")
        var runStart = -1, runLen = 0
        var k = from
        while k < flags.count {                                          // bounded by the array (rule 2)
            if flags[k] == value {
                if runLen == 0 { runStart = k }
                runLen += 1
                if runLen >= length { return runStart }
            } else {
                runLen = 0
            }
            k += 1
        }
        // A rain run that reaches the horizon counts as a start; a dry run must be complete to be a stop.
        return value && runLen > 0 ? runStart : nil
    }

    static func peakBand(_ samples: [Sample], _ status: Status) -> Band {
        assert(samples.count <= horizonMin + 1, "one hour of samples")
        assert(!samples.isEmpty, "peak of nothing")
        let range: ClosedRange<Int>
        switch status {
        case .rainingNow(let end): range = 0...max(0, (end ?? horizonMin + 1) - 1)
        case .starts(let start, let end): range = start...max(start, (end ?? horizonMin + 1) - 1)
        case .noneNextHour, .unavailable: return .none
        }
        var peak = Band.none
        for s in samples where range.contains(s.minute) { peak = max(peak, s.band) }   // bounded (rule 2)
        return peak
    }
}

/// The words. Same rule as `ConvectiveAlertText`: never imply more precision than radar extrapolation
/// has — exact minutes up to 20, then to the nearest five, and always "~".
enum RainNowcastText {

    static func minutes(_ m: Int) -> String {
        assert(m >= 0, "minutes ahead")
        assert(m <= RainNowcast.horizonMin + 1, "inside the hour")
        if m <= 0 { return "now" }
        if m <= 20 { return "~\(m) min" }
        return "~\(Int((Double(m) / 5).rounded()) * 5) min"
    }

    static func headline(_ r: RainNowcast.Result) -> String {
        assert(r.samples.count <= RainNowcast.horizonMin + 1, "one hour of samples")
        assert(r.peak != .none || !isRainStatus(r.status), "rain has a band")
        let (kind, later) = r.peak == .none ? ("Precipitation", "") : intensity(r)
        switch r.status {
        case .rainingNow(nil) where r.confidence == .persistence:
            return "\(kind) now\(later) · motion unclear, no end time"
        case .rainingNow(nil) where r.hasUnknownMinutes:
            return "\(kind) now\(later), end time unknown (no radar coverage upwind)"
        case .rainingNow(nil):
            return "\(kind) now\(later), continuing past the next hour"
        case .rainingNow(let end?):
            return "\(kind) now\(later), easing in \(minutes(end))"
        case .starts(let start, nil):
            return "\(kind) \(startPhrase(r, start))\(later)"
        case .starts(let start, let end?):
            return "\(kind) \(startPhrase(r, start))\(later), easing \(minutes(end)) from now"
        case .noneNextHour:
            guard r.confidence == .persistence, let nm = r.nearbyRainNm else {
                return "No precipitation on radar for the next hour"
            }
            return "No precipitation on radar here · nearest \(Int(nm.rounded())) NM away, direction unclear"
        case .unavailable(let reason):
            return reason
        }
    }

    /// The first minute seen on radar is only the latest start when earlier minutes have no coverage.
    private static func startPhrase(_ r: RainNowcast.Result, _ start: Int) -> String {
        assert(start > 0, "a start is ahead")
        assert(start <= RainNowcast.horizonMin, "inside the hour")
        let gap = r.samples.contains { $0.minute < start && !$0.known }
        return gap ? "by \(minutes(start)) or sooner (gap in radar coverage)" : "starting in \(minutes(start))"
    }

    /// The band when it begins (minute 0 if it already has), plus what it builds to: "Light
    /// precipitation now, becoming heavy". The peak alone would call light rain "heavy now".
    private static func intensity(_ r: RainNowcast.Result) -> (now: String, later: String) {
        assert(r.peak != .none, "called only with precipitation")
        assert(!r.samples.isEmpty, "a band comes from samples")
        var start = 0
        if case let .starts(inMin, _) = r.status { start = inMin }
        let first = r.samples.first { $0.minute == start }?.band ?? r.peak
        let band = first == .none ? r.peak : first
        return (band.label, r.peak > band ? ", becoming \(r.peak.word)" : "")
    }

    /// A dry stretch that runs into minutes without radar coverage.
    static func dryUntilCoverageEnds(lastKnownMin m: Int) -> String {
        assert(m >= -1, "minute before the first gap")
        assert(m < RainNowcast.horizonMin, "a gap inside the hour")
        if m < 0 { return "Radar coverage has gaps here, so the next hour is unknown" }
        if m == 0 { return "No precipitation on radar now, unknown after that" }
        return "No precipitation on radar for the next \(m) min, unknown after that"
    }

    /// "Echoes moving from 250° at 25 kt" or the persistence caveat.
    static func motion(_ r: RainNowcast.Result) -> String {
        assert(r.motion == nil || r.confidence == .tracked, "a vector means tracked")
        assert(r.motion.map { $0.motionKt >= 0 } ?? true, "non-negative speed")
        guard let m = r.motion else {
            return "No clear echo motion — showing what is nearby, not where it is heading"
        }
        let deg = Int(m.movingFromDeg.rounded()) % 360
        return String(format: "Echoes moving from %03d° at %d kt", deg, Int(m.motionKt.rounded()))
    }

    static func isRainStatus(_ s: RainNowcast.Status) -> Bool {
        assert(RainNowcast.horizonMin > 0, "positive horizon")
        assert(RainNowcast.rainDBZ > 0, "positive rain threshold")
        switch s {
        case .rainingNow, .starts: return true
        case .noneNextHour, .unavailable: return false
        }
    }
}
