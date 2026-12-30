import Foundation

/// The transient GPS fix the recorder samples — assembled by AppModel from `presentPosition` + the merged
/// `GPSReadout`, so the recorder never imports CoreLocation or opens a 2nd GPS session (it READS the one
/// feed the always-mounted map owns).
struct BreadcrumbFix {
    let coord: Coord
    let altFt: Double?
    let speedKt: Double?
    let track: Double?
    let source: GPSReadout.Source
}

enum RecordingState: Equatable { case idle, recording, recovered }

/// What a recording recovered from disk contains, for the prompt that offers it back to the pilot.
///
/// ⚠️ THIS TYPE EXISTS BECAUSE THE RECOVERY DID NOT. The crash-safe mirror below has been written on
/// every tenth point since it was added, and `recoverOnLaunch` has always reloaded it — into a
/// `.recovered` state that NOTHING IN THE APP EVER READ. A pilot whose app died mid-flight saw a REC
/// button that said "not recording", pressed it to start again, and `startRecording` reset the
/// accumulators and overwrote the file. The trail survived the crash and was destroyed by the
/// recovery. Reported from the air as "I lost all of my logbook track".
struct RecoveredRecording: Equatable {
    let startedAt: Date
    /// Last breadcrumb — NOT `Date()`. The app was not running in between, and billing the pilot for
    /// the hours it was shut would put a false duration in the logbook.
    let lastPointAt: Date
    let points: Int
    let distanceNM: Double
    var duration: TimeInterval { max(lastPointAt.timeIntervalSince(startedAt), 0) }
}

/// The crash-safe on-disk mirror of an in-progress recording (survives an app kill / a long flight).
private struct ActiveRecording: Codable {
    var startedAt: Date
    var aircraftCallsign: String?
    var points: [Breadcrumb]
    var stops: [FlightStop]
    var distanceNM: Double
    var maxSpeedKt: Double
    var maxAltFt: Double
    var movingTimeSec: TimeInterval
    var stoppedSince: Date?
}

/// Records the flight: on a timer while recording it samples the merged GPS into a breadcrumb trail, keeps
/// running metrics (distance / max+avg speed / max altitude / moving time) and detects stops (stationary
/// dwell → a leg boundary, tagged with the nearest airport). On stop it builds a `LoggedFlight`. Structural
/// twin of `BatteryDiagnostics` (main-actor sampler task, foreground-gated, atomic JSON persistence).
@MainActor final class FlightRecorder: ObservableObject {
    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var trail: [Breadcrumb] = []          // the map bridges this (append-only per session)

    /// Screenshot/demo ONLY (`--demo-track`): install a synthetic trail for the map to draw.
    ///
    /// `trail` is `private(set)` because every other writer is a recording in progress, and that is
    /// worth keeping. This does not start, stop or persist anything — it leaves `state`, `startedAt`
    /// and the on-disk file untouched, so a seeded trail can never be mistaken for a flight to save.
    func seedDemoTrail(_ points: [Breadcrumb]) {
        assert(state == .idle, "seedDemoTrail over a live recording would corrupt it")
        assert(!points.isEmpty, "seedDemoTrail: nothing to draw")
        trail = points
    }
    @Published private(set) var stops: [FlightStop] = []
    @Published private(set) var startedAt: Date?
    @Published private(set) var distanceNM: Double = 0
    /// A finished flight that is neither logged nor discarded, from this session or the last. There is one
    /// slot for it on disk, so no new recording starts while it is set.
    @Published private(set) var recoveredPendingSave: LoggedFlight?

    /// The trail is not reaching the disk, so a crash would lose it. Published so the pilot can be told.
    @Published private(set) var persistFailed = false
    /// A copy left by the last session could not be read, so a flight may be missing. Said once at launch.
    private(set) var recoveryProblem: String?
    /// A saved copy that would not open. It is moved aside before its name is written or cleared.
    private var unopened: Set<URL> = []

    /// Injected by AppModel: the current merged fix (nil when there's no GPS). The recorder's only input.
    var fixProvider: (() -> BreadcrumbFix?)?

    // Tuning
    private let tickSeconds: UInt64 = 2
    private let minSampleDistanceNM = 0.02      // ~37 m move gate (below this = jitter, not travel)
    private let heartbeatSec: TimeInterval = 15 // a parked plane still logs ~4 pts/min (not thousands)
    private let maxPoints = 20_000              // ~11 h moving; downsampled in place at the cap (rule 2)
    private let maxStops = 200
    private let stopSpeedKt = 3.0, taxiSpeedKt = 5.0
    private let stopDwellSec: TimeInterval = 120
    private let persistEveryNPoints = 10
    /// ⚠️ AND ON A CLOCK, because the point count alone leaves a hole. A parked or slow aircraft only
    /// appends on the 15 s heartbeat, so ten points is two and a half minutes of exposure — and the
    /// taxi and run-up before departure are exactly when a pilot is also loading plates and charts,
    /// which is when the app is most likely to be killed for memory.
    private let persistEverySec: TimeInterval = 20

    private var samplerTask: Task<Void, Never>?
    private var foregrounded = true
    private var aircraftCallsign: String?
    private var lastPoint: Breadcrumb?
    private var maxSpeedKt = 0.0, maxAltFt = 0.0, movingTimeSec: TimeInterval = 0
    private var stoppedSince: Date?
    private var openStopIndex: Int?
    private var pointsSincePersist = 0
    private var lastPersistAt = Date.distantPast

    var isRecording: Bool { state == .recording }

    /// Longer than one sampler tick, so by the time a second tap counts there has been a sample.
    static let bounceGuardSec: TimeInterval = 3

    /// Did this recording start so recently that another tap on REC is a bounce, not a decision?
    /// A clock set backwards reads as "no", so it can never lock the button.
    func justStarted(now: Date = Date()) -> Bool {
        guard state == .recording, trail.isEmpty, let start = startedAt else { return false }
        let elapsed = now.timeIntervalSince(start)
        return elapsed >= 0 && elapsed < Self.bounceGuardSec
    }

    /// A recording reloaded from disk after the app died, waiting for the pilot to resume or save it.
    /// nil in every other state.
    var recovered: RecoveredRecording? {
        guard state == .recovered, let start = startedAt, let last = trail.last else { return nil }
        return RecoveredRecording(startedAt: start, lastPointAt: last.t,
                                  points: trail.count, distanceNM: distanceNM)
    }

    /// `directory` is injectable so a test can exercise the crash-and-recover path against a temp
    /// folder. It defaults to Application Support, which is where a real recording lives — and tests
    /// MUST pass their own, because `recoverOnLaunch` runs from this initialiser and a test that
    /// shared the app's folder could both read a pilot's real in-progress flight and overwrite it.
    init(directory: URL? = nil) {
        dir = directory ?? Self.defaultDirectory
        recoverOnLaunch()
    }

    // MARK: control

    func startRecording(aircraftCallsign tail: String?) {
        assert(state != .recording, "startRecording while already recording")
        // ⚠️ REFUSES OVER A RECOVERED RECORDING, AND THAT GUARD IS THE WHOLE BUG. Without it the next
        // line resets the accumulators and the one after that overwrites the on-disk mirror, so the
        // first tap of REC after a crash destroyed the flight the crash had spared. A recovered
        // recording is ended by `resumeRecovered`, `stopRecording` or `discardRecovered` — all three
        // of which the pilot reaches from the banner — never by implicitly starting a new one.
        guard state != .recovered else { return }
        // The next flight would be written over the one still waiting to be saved.
        guard recoveredPendingSave == nil else { return }
        // One that would not open at launch may open now, and then it comes first too. If it still will not,
        // it gives up its name: beside it, this recording would be taken for its leftover at the next launch.
        guard !reopenPending() else { return }
        _ = clearTheWay(pendingURL)
        resetAccumulators()
        aircraftCallsign = tail
        startedAt = Date()
        state = .recording
        persistActive()
        startSampler()
        assert(trail.isEmpty && startedAt != nil, "startRecording: dirty start")
    }

    /// Stop and produce the finished flight (breadcrumb downsampled to the logbook cap). Persists it to a
    /// pending slot so a crash during the save prompt can't lose it. Returns nil if nothing was recorded.
    func stopRecording() -> LoggedFlight? {
        guard state == .recording || state == .recovered, let start = startedAt else { return nil }
        // A recovered flight ended when its last breadcrumb was laid down, not now: the app was shut
        // in between, and `Date()` here would log the hours it spent closed as time in the air.
        let end = state == .recovered ? (trail.last?.t ?? start) : Date()
        let flight = buildFlight(start: start, end: end)
        endSession()
        // ⚠️ THIS ORDER IS LOAD-BEARING AND IT USED TO BE THE OTHER WAY ROUND. The active mirror
        // was deleted BEFORE the finished flight was written, so a kill in the window between the
        // two — and a kill is the entire reason this mechanism exists — left NEITHER file on disk
        // and lost the flight outright. The window is small; the loss is total, and it lands on the
        // one action a pilot takes believing their flight is now safe.
        //
        // Writing the pending save FIRST means the worst case is both files existing, which
        // `recoverOnLaunch` resolves in the pilot's favour rather than losing anything.
        //
        // And only once that write has WORKED. On a full disk the mirror is the only copy there is.
        guard let flight else { deleteFile(activeURL); return nil }
        recoveredPendingSave = flight
        if persistPending(flight) { deleteFile(activeURL) }
        assert(state == .idle, "stopRecording: state not reset")
        return flight
    }

    private func endSession() {
        stopSampler()
        state = .idle
        trail = []; stops = []; startedAt = nil; distanceNM = 0; persistFailed = false
    }

    /// The flight as it stands, WITHOUT stopping. The save sheet opens over a recording that is still
    /// running, so a mistaken tap on REC can be backed out of with nothing lost: the sampler, the
    /// on-disk mirror and the accumulators are all untouched here. This snapshot is what gets logged
    /// if the pilot taps Save (see `AppModel.saveFlight`). nil when not recording or nothing was caught.
    func previewFlight() -> LoggedFlight? {
        guard state == .recording, let start = startedAt else { return nil }
        let flight = buildFlight(start: start, end: Date())
        assert(state == .recording, "previewFlight: must not change the recording state")
        return flight
    }

    func resumeRecovered() {
        guard state == .recovered else { return }
        _ = clearTheWay(pendingURL)      // as in startRecording; there is no room to offer that flight as well
        state = .recording
        startSampler()
    }
    func discardRecovered() {
        guard state == .recovered else { return }
        state = .idle; trail = []; stops = []; startedAt = nil; distanceNM = 0; deleteFile(activeURL)
    }
    /// The flight has its answer (logged or discarded), so its copies go. The mirror goes too: it is still
    /// there when the pending write failed, and would come back as a recovered flight.
    func clearPendingSave() {
        recoveredPendingSave = nil
        deleteFile(pendingURL)
        if state == .idle { deleteFile(activeURL) }
    }

    /// Keep this flight, with the pilot's edits, until it is logged or discarded. Ends the recording it came
    /// from. Called BEFORE the logbook write, so a kill on either side of that write leaves one flight with
    /// one id. False when it could not be written; the older copies are then left alone.
    func keepForRetry(_ flight: LoggedFlight) -> Bool {
        if state != .idle { endSession() }
        recoveredPendingSave = flight
        guard persistPending(flight) else { return false }
        deleteFile(activeURL)
        assert(state == .idle, "keepForRetry: the recorder must be stopped")
        return true
    }

    /// Scene-phase gating (from AppModel.handleScenePhase). Backgrounding flushes so no fix is lost; note the
    /// app uses WhenInUse GPS so the trail HAS a time gap while backgrounded — honest, and crash-safe on disk.
    func setForegrounded(_ active: Bool) {
        foregrounded = active
        if active, state == .idle { _ = reopenPending() }     // so REC shows it before it is tapped
        guard state == .recording else { return }
        active ? startSampler() : { persistActive(); stopSampler() }()
    }

    // MARK: sampler

    private func startSampler() {
        guard samplerTask == nil, foregrounded, state == .recording else { return }
        // ⚠️ `Task {}` INHERITS this @MainActor context, so `tick()` is a plain main-actor call — the sleep is
        // the loop's only suspension point. An `await` on it is inert (and warns); it never bought a hop.
        samplerTask = Task { [weak self] in
            while !Task.isCancelled {                                 // bounded by cancellation (rule 2)
                try? await Task.sleep(nanoseconds: (self?.tickSeconds ?? 2) * 1_000_000_000)
                self?.tick()
            }
        }
    }
    private func stopSampler() { samplerTask?.cancel(); samplerTask = nil }

    #if DEBUG
    /// Drive one sample synchronously. The sampler is a 2-second timer and a deterministic test cannot
    /// wait on it; same pattern and same reason as `CIFP.reopenForTests`. Test-only — the branch does
    /// not exist in a release build.
    func forceSampleForTests() { tick() }
    #endif

    private func tick() {
        guard state == .recording, let fix = fixProvider?() else { return }   // no fix → skip; timer keeps running
        guard fix.coord.lat.isFinite, fix.coord.lon.isFinite else { return }
        let now = Date()
        if shouldAppend(fix, now: now) { append(fix, now: now) }
    }

    private func shouldAppend(_ fix: BreadcrumbFix, now: Date) -> Bool {
        guard let last = lastPoint else { return true }              // first point always
        let seg = Geo.nmBetween(last.coord, fix.coord)
        return seg >= minSampleDistanceNM || now.timeIntervalSince(last.t) >= heartbeatSec
    }

    private func append(_ fix: BreadcrumbFix, now: Date) {
        let point = Breadcrumb(t: now, lat: fix.coord.lat, lon: fix.coord.lon,
                               altFt: fix.altFt, speedKt: fix.speedKt, track: fix.track)
        accumulate(point, fix: fix, now: now)
        trail.append(point)
        lastPoint = point
        if trail.count >= maxPoints { downsample() }
        pointsSincePersist += 1
        if pointsSincePersist >= persistEveryNPoints
            || now.timeIntervalSince(lastPersistAt) >= persistEverySec {
            pointsSincePersist = 0
            persistActive()
        }
        assert(trail.count <= maxPoints, "append: trail exceeded cap")
        assert(distanceNM >= 0, "append: negative distance")
    }

    /// Running metrics + stop detection. Distance/time accumulate BEFORE any downsampling, so dropping stored
    /// points never loses them (the scalars are authoritative, the trail is just for drawing).
    private func accumulate(_ point: Breadcrumb, fix: BreadcrumbFix, now: Date) {
        guard let last = lastPoint else { maxAltFt = fix.altFt ?? 0; return }
        let dt = now.timeIntervalSince(last.t)
        let seg = Geo.nmBetween(last.coord, point.coord)
        let effSpeed = fix.speedKt ?? (dt > 0 ? seg / (dt / 3600) : 0)
        if seg >= minSampleDistanceNM { distanceNM += seg }         // jitter under the gate never inflates distance
        maxAltFt = max(maxAltFt, fix.altFt ?? 0)
        maxSpeedKt = max(maxSpeedKt, effSpeed)
        if effSpeed >= taxiSpeedKt { movingTimeSec += dt }
        detectStop(point, effSpeed: effSpeed, now: now)
    }

    private func detectStop(_ point: Breadcrumb, effSpeed: Double, now: Date) {
        if effSpeed <= stopSpeedKt {
            let since = stoppedSince ?? now
            stoppedSince = since
            if now.timeIntervalSince(since) >= stopDwellSec {
                if let i = openStopIndex, stops.indices.contains(i) {
                    stops[i].durationSec = now.timeIntervalSince(since)
                } else {
                    let stop = FlightStop(id: UUID(), lat: point.lat, lon: point.lon, arrivedAt: since,
                                          durationSec: now.timeIntervalSince(since), airport: nil)
                    if stops.count >= maxStops { stops.removeFirst() }
                    stops.append(stop); openStopIndex = stops.count - 1
                    resolveAirport(for: stop.id, coord: point.coord)
                    _ = stop
                }
            }
        } else { stoppedSince = nil; openStopIndex = nil }          // moving again → close any open stop
    }

    /// Nearest FAA airport within a few NM, resolved OFF-MAIN (NavDatabase.nearby scans ~90k idents) and
    /// patched back onto the stop on the main actor.
    private func resolveAirport(for id: UUID, coord: Coord) {
        Task.detached(priority: .utility) { [weak self] in
            let d = 0.1
            let box = BBox(minLat: coord.lat - d, minLon: coord.lon - d, maxLat: coord.lat + d, maxLon: coord.lon + d)
            let near = NavDatabase.nearby(box, types: [0], limit: 8)
                .min { Geo.nmBetween($0.coord, coord) < Geo.nmBetween($1.coord, coord) }
            guard let apt = near, Geo.nmBetween(apt.coord, coord) <= 5 else { return }
            await MainActor.run { [weak self] in
                guard let self, let i = self.stops.firstIndex(where: { $0.id == id }) else { return }
                self.stops[i].airport = apt.ident
            }
        }
    }

    private func downsample() {
        var kept: [Breadcrumb] = []
        for (i, p) in trail.enumerated() where i % 2 == 0 || i == trail.count - 1 { kept.append(p) }  // bounded
        assert(kept.count < trail.count, "downsample: nothing dropped")
        trail = kept
    }

    private func resetAccumulators() {
        trail = []; stops = []; distanceNM = 0; maxSpeedKt = 0; maxAltFt = 0; movingTimeSec = 0
        lastPoint = nil; stoppedSince = nil; openStopIndex = nil; pointsSincePersist = 0
        lastPersistAt = .distantPast
    }

    // MARK: build + persistence

    private func buildFlight(start: Date, end: Date) -> LoggedFlight? {
        guard !trail.isEmpty else { return nil }
        let elapsed = max(end.timeIntervalSince(start), 0)
        let avg = movingTimeSec > 0 ? distanceNM / (movingTimeSec / 3600) : 0
        let crumbs = Self.downsampled(trail, to: LoggedFlight.maxBreadcrumb)
        assert(crumbs.count <= LoggedFlight.maxBreadcrumb, "buildFlight: breadcrumb over cap")
        return LoggedFlight(id: UUID(), startedAt: start, endedAt: end, durationSec: elapsed,
                            distanceNM: distanceNM, maxSpeedKt: maxSpeedKt, avgSpeedKt: avg,
                            maxAltFtMSL: maxAltFt, stops: stops, aircraftCallsign: aircraftCallsign,
                            aircraftType: nil, notes: "", breadcrumb: crumbs)
    }

    /// Even-stride downsample keeping first + last. Bounded; >=2 assertions.
    static func downsampled(_ pts: [Breadcrumb], to cap: Int) -> [Breadcrumb] {
        assert(cap >= 2, "downsampled: cap too small")
        guard pts.count > cap else { return pts }
        let stride = Int((Double(pts.count) / Double(cap)).rounded(.up))
        assert(stride >= 1, "downsampled: bad stride")
        var out: [Breadcrumb] = []
        for (i, p) in pts.enumerated() where i % stride == 0 { out.append(p) }   // bounded by pts.count
        if let last = pts.last, out.last != last { out.append(last) }
        return out
    }

    /// Decode one of the two copies. One that will not decode is moved aside, never written over.
    private func readCopy<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        switch StoredFile.read(url) {
        case .missing: return nil
        case .unreadable: unopened.insert(url)
        case .data(let d):
            if let v = try? JSONDecoder().decode(T.self, from: d) { return v }
            if !StoredFile.moveAside(url) { unopened.insert(url) }
        }
        recoveryProblem = "A flight from last time could not be read. Its file is kept on this device."
        return nil
    }

    /// Try once more to read a waiting flight that would not open at launch. True when it is now held.
    private func reopenPending() -> Bool {
        guard recoveredPendingSave == nil, unopened.contains(pendingURL),
              case .data(let d) = StoredFile.read(pendingURL),
              let flight = try? JSONDecoder().decode(LoggedFlight.self, from: d) else { return false }
        unopened.remove(pendingURL)
        recoveredPendingSave = flight
        return true
    }

    /// The mirror beside a finished flight is that flight's leftover only if both began at the same moment.
    /// Any other is a flight of its own, and is kept.
    private func clearMirror(_ a: ActiveRecording, beside finished: LoggedFlight) {
        guard a.startedAt != finished.startedAt else { deleteFile(activeURL); return }
        if !StoredFile.moveAside(activeURL) { unopened.insert(activeURL) }
        recoveryProblem = "A second flight from last time is not in the logbook. Its file is kept on this device."
    }

    private func recoverOnLaunch() {
        let pending = readCopy(LoggedFlight.self, pendingURL)
        if let pending { recoveredPendingSave = pending }
        guard let a = readCopy(ActiveRecording.self, activeURL), !a.points.isEmpty else { return }
        // ⚠️ BOTH FILES CAN EXIST, AND THE FINISHED FLIGHT WINS. `stopRecording` now writes the
        // pending save before deleting the active mirror, so a kill between those two leaves the
        // mirror behind as a stale copy of a recording that has ALREADY been closed off. Recovering
        // it as well would hand the pilot a save sheet AND a "resume this flight" banner for the
        // same flight, and resuming would append new points onto a trail finished minutes ago — one
        // flight logged twice, the second one wrong. The mirror is the stale one, so it goes.
        if let pending { clearMirror(a, beside: pending); return }
        trail = a.points; stops = a.stops; startedAt = a.startedAt; aircraftCallsign = a.aircraftCallsign
        distanceNM = a.distanceNM; maxSpeedKt = a.maxSpeedKt; maxAltFt = a.maxAltFt
        movingTimeSec = a.movingTimeSec; stoppedSince = a.stoppedSince; lastPoint = a.points.last
        // Only a stop the aircraft was still sitting in is carried on. One it had left stays closed, or
        // the next stop's time would be written onto that airport.
        if let since = a.stoppedSince, let last = a.stops.last, abs(since.timeIntervalSince(last.arrivedAt)) < 1 {
            openStopIndex = a.stops.count - 1
        }
        state = .recovered                                          // don't auto-resume the timer (GPS may be down)
    }

    private func persistActive() {
        guard let start = startedAt else { return }
        let a = ActiveRecording(startedAt: start, aircraftCallsign: aircraftCallsign, points: trail, stops: stops,
                                distanceNM: distanceNM, maxSpeedKt: maxSpeedKt, maxAltFt: maxAltFt,
                                movingTimeSec: movingTimeSec, stoppedSince: stoppedSince)
        let ok = store(a, at: activeURL)
        if persistFailed == ok { persistFailed = !ok }
        lastPersistAt = Date()     // of the attempt: a full disk is tried again on the same clock, not every sample
    }
    private func persistPending(_ flight: LoggedFlight) -> Bool { store(flight, at: pendingURL) }

    private func store<T: Encodable>(_ value: T, at url: URL) -> Bool {
        guard clearTheWay(url), let d = try? JSONEncoder().encode(value) else { return false }
        return StoredFile.write(d, to: url)
    }
    /// Move a copy that would not open out of the way. True when the name is free to use.
    private func clearTheWay(_ url: URL) -> Bool {
        guard unopened.contains(url) else { return true }
        guard StoredFile.moveAside(url) else { return false }
        unopened.remove(url)
        return true
    }
    private func deleteFile(_ url: URL) {
        guard !unopened.contains(url) else { _ = clearTheWay(url); return }
        try? FileManager.default.removeItem(at: url)
    }

    private static var defaultDirectory: URL {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
    }
    private let dir: URL
    private var activeURL: URL { dir.appendingPathComponent("flight_recorder_active_v1.json") }
    private var pendingURL: URL { dir.appendingPathComponent("flight_recorder_pending_v1.json") }
}
