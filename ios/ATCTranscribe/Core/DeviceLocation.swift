import Foundation
import CoreLocation

/// Continuous device-GPS ownship — for the cockpit iPad/iPhone with NO Stratux. A plain (non-@MainActor)
/// object like `OneShotLocation`: `CLLocationManager` is created on the main thread and delivers its
/// callbacks there, and the project's Swift 5 mode doesn't enforce actor isolation on the delegate.
///
/// Observed DIRECTLY by the views that plot ownship (map + plate viewer) — a nested ObservableObject on
/// AppModel doesn't republish its parent (see the Flight Bag C2 fix). GPS lifecycle is owned by the
/// always-mounted home map (MapHostView starts it once) and paused/resumed by scene phase, so it's a
/// single session that the other tabs only READ (they no longer start/stop it, which used to leave the
/// map's ownship marker frozen). The map draws its own ownship symbol from this feed — MKMapView's
/// built-in `showsUserLocation` (a redundant second GPS session) is off.
///
/// Every fix is also folded into `GPSIntegrityMonitor`, which is why `DeviceFix` carries the receiver's
/// uncertainty estimates as well as its position: iOS exposes no DOP, satellite count or raw GNSS, so the
/// only integrity evidence available is those estimates plus the disagreement between position and
/// velocity. `integrity` is what the map and the GPS bar read to decide how a fix is MARKED. It never
/// decides whether the fix is used.
final class DeviceLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var coord: Coord?
    @Published private(set) var courseDeg: Double?      // true course when moving (>= 0), else nil
    /// The live snapshot (alt/speed/accuracy) behind every GPS number. nil once a moving aircraft's fixes
    /// stop: the map keeps drawing `coord`, marked, but a frozen altitude or speed must not read as current.
    @Published private(set) var fix: DeviceFix?
    /// The last snapshot received, live or not. Only for uses that say so or that fail safe on an old value.
    private(set) var lastFix: DeviceFix?
    /// The last altitude, speed and course, for a fix that comes without them.
    private(set) var known = GPSKnownNumbers()
    /// When the receiver last said anything, published or not: a parked receiver repeats itself, and the
    /// repeats are not published. nil when nothing has been heard this session.
    var heardAt: Date? { isSimulating ? fix?.timestamp : monitor.lastFix?.timestamp }
    /// The last ground speed the receiver gave. Kept through `stop()`, unlike the position: an airplane
    /// that was flying when the app left the screen is still flying when it comes back.
    private(set) var lastKnownSpeedKt: Double?
    /// Current integrity verdict — drives the accuracy ring, the ownship colour and the words in the GPS bar.
    @Published private(set) var integrity = GPSIntegrityAssessment()

    private let manager = CLLocationManager()
    private let monitor = GPSIntegrityMonitor()
    private var running = false
    /// False while iOS gives this app only an approximate location (Settings, Precise Location off).
    private(set) var isPrecise = true
    /// Someone asked for GPS. Outlives a refusal, so granting Location later starts the feed.
    private var wanted = false

    #if DEBUG
    /// `--force-gps-integrity nominal|degraded|unreliable|suspect|lost` — pin the verdict so the states a
    /// real receiver reaches only on a bad day can be seen on demand. DEBUG only; see
    /// `GPSIntegrityMonitor.forcedState`. An unrecognised value is ignored rather than guessed at.
    private static var launchForcedIntegrity: GPSIntegrityState? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--force-gps-integrity"), i + 1 < a.count else { return nil }
        switch a[i + 1].lowercased() {
        case "nominal":    return .nominal
        case "degraded":   return .degraded
        case "unreliable": return .unreliable
        case "suspect":    return .suspect
        case "lost":       return .unreliable
        default:           return nil
        }
    }
    /// `lost` also withholds the fix, two minutes back, so the last-known marking can be seen.
    private static let forcedLost: Bool = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--force-gps-integrity"), i + 1 < a.count else { return false }
        return a[i + 1].lowercased() == "lost"
    }()
    /// Parsed once — this is read on every published verdict.
    private let forcedIntegrity = DeviceLocation.launchForcedIntegrity
    #endif

    /// Every verdict this type publishes goes through here, so the pin applies to the real monitor and
    /// to the flight simulator's synthetic assessment alike. Identity in a release build.
    private func forced(_ a: GPSIntegrityAssessment) -> GPSIntegrityAssessment {
        #if DEBUG
        guard let s = forcedIntegrity else { return a }
        return GPSIntegrityMonitor.forcing(a, to: s)
        #else
        return a
        #endif
    }
    var isRunning: Bool { running }
    /// A fix that simply STOPS arriving has no callback, so the monitor is re-evaluated on this cadence.
    /// (The monitor gates staleness on motion — a parked receiver may be legitimately silent, so only a
    /// moving fix that goes quiet counts.)
    private var staleTimer: Timer?
    private static let staleTickS: TimeInterval = 5

    // MARK: simulated flight (developer diagnostics only)

    /// True while a SIMULATED position is being published instead of the receiver's. Everything that
    /// draws ownship watches this so the state can never be invisible.
    @Published private(set) var isSimulating = false
    private var sim: ApproachSimulator?
    private var simTimer: Timer?
    private var simSpeedMultiplier: Double = 1
    private var simPaused = false
    /// Model tick. 4 Hz is smooth on the profile view without being a precision timer.
    private static let simTickS: TimeInterval = 0.25
    /// Last model sample, for the control panel's readout.
    fileprivate var simSample: ApproachSimulator.Sample? {
        get { _simSample }
        set { _simSample = newValue }
    }
    private var _simSample: ApproachSimulator.Sample?

    /// Bounded log of this session's integrity state transitions (diagnostics / flight log).
    var integrityEvents: [GPSIntegrityEvent] { monitor.events }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        // No distance filter here: the 15 m one went silent when a taxiing aircraft braked to a stop, with
        // a moving speed as its last word, which looks exactly like lost GPS. `isWorthPublishing` does the
        // thinning instead, so a parked aircraft still doesn't re-render the map every second.
        // NOTE: with `pausesLocationUpdatesAutomatically = false` the GPS
        // radio itself is NOT duty-cycled — that's a deliberate tradeoff (an EFB must never silently stop
        // tracking on the ramp/run-up), accepting the steady radio draw. `activityType` only tunes iOS's
        // filtering heuristics, it does not pause the radio while auto-pause is off. (This out-of-process
        // `locationd` cost is invisible to the in-app CPU sampler — it is a battery, not a cpu%, contributor.)
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
    }

    /// Begin continuous updates if authorized (asks once if undetermined; updates then begin in
    /// `locationManagerDidChangeAuthorization`). Idempotent.
    ///
    /// `status` is for a test. A refusal given while the app was away is only seen here, and it must take the
    /// position with it: without permission nothing will ever say where the aircraft is now.
    func start(status: CLAuthorizationStatus? = nil) {
        wanted = true
        guard !running else { return }
        running = true
        precisionChanged(to: manager.accuracyAuthorization)
        switch status ?? manager.authorizationStatus {
        case .notDetermined:                       manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: startFeed()
        default:                                                        // denied / restricted — wait for a grant
            running = false
            if !isSimulating { clearPosition() }
        }
    }

    func stop() {
        wanted = false
        running = false
        manager.stopUpdatingLocation()
        staleTimer?.invalidate()
        staleTimer = nil
        // A simulation MUST NOT survive the session that hosted it. Relying on the caller to disarm
        // first would make "is the position real?" depend on call order, and the scene-phase path calls
        // stop() on backgrounding — so an armed simulation would come back with the app.
        stopSimulation()
        clearPosition()                     // a resumed session must not start from where this one ended
    }

    /// Stop the receiver while the app is off the screen, and keep the last position, marked as old. Coming
    /// back to an empty map helps nobody, and where the aircraft was is true as long as it says so.
    func pause(now: Date = Date()) {
        guard !isSimulating, lastFix != nil else { stop(); return }
        wanted = false
        running = false
        manager.stopUpdatingLocation()
        staleTimer?.invalidate()
        staleTimer = nil
        courseDeg = nil
        fix = nil
        integrity = forced(monitor.pause(now: now))
    }

    /// The flight is over, so a position that stepped away in it has nothing left to come back to. Or the pilot
    /// has checked the position and says it is right.
    func forgetDisplacement(now: Date = Date()) {
        guard integrity.displacedM != nil else { return monitor.forgetDisplacement() }
        monitor.forgetDisplacement()
        integrity = forced(monitor.tick(now: now))
    }

    /// Forget the position AND the verdict. Clearing the verdict alone left the old point with nothing
    /// against it: `.unknown` passes every gate, and an empty monitor can never call it stale.
    private func clearPosition() {
        monitor.reset()
        coord = nil
        courseDeg = nil
        fix = nil
        lastFix = nil
        known = GPSKnownNumbers()
        integrity = GPSIntegrityAssessment()
    }

    deinit { staleTimer?.invalidate(); simTimer?.invalidate() }

    /// Feed + staleness tick start together and stop together — one lifecycle, so no timer outlives the
    /// feed it watches.
    private func startFeed() {
        // Re-entrant: `locationManagerDidChangeAuthorization` calls this whenever authorization changes,
        // which can happen mid-simulation. Restarting the receiver then would interleave real fixes with
        // simulated ones in the same publisher — the one state that would be genuinely dangerous.
        guard !isSimulating else { return }
        manager.startUpdatingLocation()
        staleTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: Self.staleTickS, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            self.checkStaleness(now: Date())
        }
        t.tolerance = 1                     // let the OS coalesce it — not a precision timer
        staleTimer = t
    }

    /// One staleness tick. Internal so a test can supply the clock.
    func checkStaleness(now: Date) {
        guard !isSimulating else { return }
        let verdict = monitor.tick(now: now)
        if verdict.isFixStale, fix != nil { fix = nil }     // before `integrity`: its observers read `fix`
        integrity = forced(verdict)
    }

    /// Older than this on arrival, a location is one CoreLocation kept from before, not where we are.
    static let maxArrivalAgeS = GPSIntegrityMonitor.Config().staleWarnS

    /// Does this fix change anything a screen shows? A parked receiver reports every second.
    static func isWorthPublishing(_ new: DeviceFix, after old: DeviceFix?) -> Bool {
        guard let old else { return true }
        if Geo.nmBetween(old.coord, new.coord) * 1852 >= 15 { return true }
        if abs((new.groundSpeedMps ?? 0) - (old.groundSpeedMps ?? 0)) >= 1 { return true }
        if accuracyReadsDifferently(new, old) { return true }
        guard let a = old.altitudeMSLm, let b = new.altitudeMSLm else {
            return (old.altitudeMSLm == nil) != (new.altitudeMSLm == nil)
        }
        return abs(b - a) >= 15
    }

    /// The signal bars and AGL are drawn from the accuracy, so a parked iPad must follow it as well.
    private static func accuracyReadsDifferently(_ new: DeviceFix, _ old: DeviceFix) -> Bool {
        // Under a meter is noise: a receiver hovering at the edge of a bar would redraw every second.
        if abs(new.horizontalAccuracyM - old.horizontalAccuracyM) >= 1,
           FixQuality(horizontalAccuracyM: new.horizontalAccuracyM)
            != FixQuality(horizontalAccuracyM: old.horizontalAccuracyM) { return true }
        guard let a = old.verticalAccuracyM, let b = new.verticalAccuracyM else {
            return (old.verticalAccuracyM == nil) != (new.verticalAccuracyM == nil)
        }
        // AGL dims past the first limit and goes blank past the second.
        let limits = [TerrainElevation.coarseVerticalAccuracyM, TerrainElevation.maxVerticalAccuracyM]
        return abs(b - a) >= 10 || limits.contains { (a > $0) != (b > $0) }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard !isSimulating else { return }        // a late real fix must not overwrite the simulation
        // Negative accuracy = invalid. An external receiver feeds CoreLocation too, so the size is checked as well.
        guard let l = locs.last, FeedNumber.within(l.horizontalAccuracy, 0...1e7) != nil,
              FeedNumber.coordinate(lat: l.coordinate.latitude, lon: l.coordinate.longitude) != nil else { return }
        guard Date().timeIntervalSince(l.timestamp) <= Self.maxArrivalAgeS else { return }   // cached, not live
        let c = Coord(lat: l.coordinate.latitude, lon: l.coordinate.longitude)
        var f = Self.widen(l, coord: c)
        f.isApproximate = !isPrecise
        // A replay of the fix that went quiet is not GPS coming back.
        if integrity.isFixStale, let last = monitor.lastFix, f.timestamp <= last.timestamp { return }
        let verdict = monitor.ingest(f)
        if let kt = f.groundSpeedKt { lastKnownSpeedKt = kt }
        known.note(f, movingMps: monitor.config.staleMotionMps)
        assert(f.horizontalAccuracyM >= 0, "a widened fix must carry a valid accuracy")
        let verdictChanged = verdict.state != integrity.state || verdict.reasons != integrity.reasons
            || verdict.isJumpUnproven != integrity.isJumpUnproven || verdict.isMoving != integrity.isMoving
        guard verdictChanged || Self.isWorthPublishing(f, after: fix) else { return }
        coord = c
        // Course is published only when the monitor trusts it: below taxi speed, or outside its 1-sigma
        // limit, GPS course is noise and must not drive a heading-up rotation or a wind-correction angle.
        courseDeg = verdict.courseUsable ? f.courseDeg : nil
        fix = f
        lastFix = f
        integrity = forced(verdict)
    }

    /// Widen a `CLLocation` into the app's fix record. Every CoreLocation invalid sentinel is resolved
    /// HERE (speed/course < 0, verticalAccuracy <= 0 all mean "not available") so nothing downstream can
    /// mistake a sentinel for a measurement.
    private static func widen(_ l: CLLocation, coord c: Coord) -> DeviceFix {
        assert(l.horizontalAccuracy >= 0, "caller must reject invalid fixes")
        var f = DeviceFix(coord: c,
                          altitudeMSLm: l.verticalAccuracy > 0 ? FeedNumber.within(l.altitude, -1e5...1e5) : nil,
                          groundSpeedMps: FeedNumber.within(l.speed, 0...1e4),
                          courseDeg: l.course >= 0 ? l.course : nil,
                          horizontalAccuracyM: l.horizontalAccuracy)
        f.timestamp = l.timestamp
        f.verticalAccuracyM = l.verticalAccuracy > 0 ? l.verticalAccuracy : nil
        f.speedAccuracyMps = l.speedAccuracy >= 0 ? l.speedAccuracy : nil
        f.courseAccuracyDeg = l.courseAccuracy >= 0 ? l.courseAccuracy : nil
        if #available(iOS 15.0, macOS 12.0, *) {
            f.altitudeEllipsoidalM = l.verticalAccuracy > 0 ? l.ellipsoidalAltitude : nil
            // On a real device this flag means someone is feeding the app a fake position — a hard spoof
            // signal. In the SIMULATOR every fix is software-generated, so the flag carries no information
            // there; honouring it would pin the app to `suspect`, hide ownship, and make the Simulator QA
            // pass (and the UI tests) meaningless.
            #if targetEnvironment(simulator)
            f.isSimulated = false
            #else
            f.isSimulated = l.sourceInformation?.isSimulatedBySoftware ?? false
            #endif
            f.isFromAccessory = l.sourceInformation?.isProducedByAccessory ?? false
        }
        return f
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        precisionChanged(to: m.accuracyAuthorization)
        authorizationChanged(to: m.authorizationStatus)
    }

    /// Internal so a test can supply the setting. The jump between an exact and a blurred position is not
    /// motion, so the two are never compared: the old position goes, and the next fix starts afresh.
    func precisionChanged(to accuracy: CLAccuracyAuthorization) {
        let precise = accuracy != .reducedAccuracy
        guard precise != isPrecise else { return }
        isPrecise = precise
        if !isSimulating { clearPosition() }
    }

    /// Internal so a test can supply the status. Keyed on `wanted`, not `running`: a refusal stops the
    /// feed, and the grant that follows it from Settings has to be able to start it again.
    func authorizationChanged(to status: CLAuthorizationStatus) {
        guard wanted else {
            if status == .denied || status == .restricted, !isSimulating { clearPosition() }
            return
        }
        switch status {
        case .notDetermined: return                    // the question is still on screen
        // MUST go through startFeed(), not startUpdatingLocation() alone: this is the deferred-grant
        // path taken on a FRESH INSTALL (start() hit `.notDetermined` and only asked for permission).
        // startFeed() is the sole place the staleness timer is scheduled, and that timer is the only
        // thing that runs the jam / lost-lock detector. Calling startUpdatingLocation() here would begin
        // the fix stream with no staleness timer, so a GPS that went quiet in flight during the first
        // session would never escalate to unreliable — it would keep drawing the last position as
        // trusted ownship, the exact unsafe-direction failure the timer exists to prevent.
        case .authorizedWhenInUse, .authorizedAlways:
            running = true
            startFeed()
        default:
            running = false
            manager.stopUpdatingLocation()
            staleTimer?.invalidate()
            staleTimer = nil
            if !isSimulating { clearPosition() }       // nothing will ever age this point again
        }
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - Simulated flight

extension DeviceLocation {

    /// Begin publishing a SIMULATED position in place of the receiver's.
    ///
    /// This exists so the approach vertical guidance can be flown on the ground. It is a developer
    /// diagnostic and is gated behind `AppModel.armGPSSimulator()`, which refuses whenever a real
    /// aircraft could be involved.
    ///
    /// THE INTEGRITY MONITOR IS DELIBERATELY BYPASSED. Feeding it these fixes would be worse than
    /// useless: at any meaningful speed multiplier the displacement per wall-clock second exceeds what
    /// `GPSIntegrityMonitor` allows, so it would latch `.suspect`, and `.suspect` suppresses ownship —
    /// hiding the very aircraft under test. The assessment published here is hand-built and states
    /// `.nominal`, which is honest: the simulated stream really does have no integrity faults. What
    /// keeps this safe is not the monitor but `isSimulating` being published and shown, everywhere.
    func startSimulation(_ simulator: ApproachSimulator, speedMultiplier: Double = 1) {
        assert(speedMultiplier >= 1 && speedMultiplier <= 20, "startSimulation: implausible multiplier")
        manager.stopUpdatingLocation()
        staleTimer?.invalidate()
        staleTimer = nil
        monitor.reset()
        sim = simulator
        simSpeedMultiplier = min(max(speedMultiplier, 1), 20)
        simPaused = false
        isSimulating = true
        simTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: Self.simTickS, repeats: true) { [weak self] _ in
            self?.tickSimulation()
        }
        t.tolerance = Self.simTickS / 4
        simTimer = t
        tickSimulation()                       // publish immediately rather than after the first tick
    }

    /// Park a simulated airplane at one point and hold it there — no approach, no motion, just a
    /// position and a height that stay put. `startSimulation` needs an `ApproachSimulator`, and so
    /// needs an activated approach; the layers that consume ownship ENERGY (the glide footprint) need
    /// only a fix, and pinning them to an approach makes them untestable and unable to be demonstrated.
    ///
    /// Publishes through `publish` like every other simulated fix, so `isSimulating` is set and every
    /// SIM indicator in the app lights up. Ground speed is zero, which makes `courseUsable` false —
    /// correct, since a stationary airplane has no track.
    /// `headingDeg` sets the track the fix reports. It is optional because a PARKED airplane has
    /// no track — ground speed is zero and `courseUsable` is correctly false — but the glide bench
    /// needs one: the footprint is wind-distorted and therefore directional, and the approach
    /// planner picks a landing direction relative to where you are pointed. Passing nil keeps the
    /// old stationary behaviour exactly.
    func holdSimulation(at c: Coord, altitudeFtMSL: Double, headingDeg: Double? = nil,
                        groundSpeedKt: Double = 0) {
        assert(altitudeFtMSL.isFinite, "holdSimulation: non-finite altitude")
        assert(c.lat >= -90 && c.lat <= 90, "holdSimulation: latitude out of range")
        manager.stopUpdatingLocation()
        staleTimer?.invalidate()
        staleTimer = nil
        monitor.reset()
        simTimer?.invalidate()
        simTimer = nil
        sim = nil
        simPaused = false
        isSimulating = true
        publish(ApproachSimulator.Sample(coord: c, altitudeFtMSL: altitudeFtMSL,
                                         groundSpeedKt: groundSpeedKt,
                                         courseDegTrue: headingDeg ?? 0,
                                         distanceToThresholdNm: 0, phase: .levelAtFloor,
                                         verticalSpeedFpm: 0))
    }

    /// Stop the simulation and hand the publishers back to the receiver. Idempotent.
    func stopSimulation() {
        guard isSimulating || simTimer != nil else { return }
        simTimer?.invalidate()
        simTimer = nil
        sim = nil
        isSimulating = false
        simPaused = false
        clearPosition()                        // back to `.unknown` until a real fix arrives
        if running { startFeed() }
    }

    func setSimulation(paused: Bool) { simPaused = paused }
    func setSimulation(speedMultiplier: Double) {
        assert(speedMultiplier > 0, "setSimulation: non-positive multiplier")
        simSpeedMultiplier = min(max(speedMultiplier, 1), 20)
    }
    func updateSimulation(config: ApproachSimulator.Config) { sim?.update(config: config) }
    func placeSimulation(atNm d: Double) { sim?.place(atNm: d) }
    func flySimulatedMissed() { sim?.flyMissed() }
    /// The model's current sample, for the control panel's live readout.
    var simulationSample: ApproachSimulator.Sample? { simSample }

    /// One model step, published through the same four properties a real fix uses.
    private func tickSimulation() {
        guard isSimulating, !simPaused, var s = sim else { return }
        // The multiplier scales FLIGHT time per wall-clock tick. Ground speed itself is never scaled —
        // it is what `requiredVerticalSpeedFpm` consumes, and inflating it would make the advisory
        // describe an airplane nobody is flying.
        let sample = s.step(dt: Self.simTickS * simSpeedMultiplier)
        sim = s
        simSample = sample
        publish(sample)
    }

    private func publish(_ sample: ApproachSimulator.Sample) {
        var f = DeviceFix(coord: sample.coord,
                          altitudeMSLm: sample.altitudeFtMSL * 0.3048,
                          groundSpeedMps: sample.groundSpeedKt * 0.514444,
                          courseDeg: sample.courseDegTrue,
                          horizontalAccuracyM: 5)
        f.timestamp = Date()
        f.verticalAccuracyM = 3
        // The model flies in altitudes above sea level and knows no geoid. Taking the two as equal is off by up
        // to 350 ft against real traffic, and exact against `Aircraft.demoTargets`, which does the same.
        f.altitudeEllipsoidalM = f.altitudeMSLm
        f.speedAccuracyMps = 0.5
        f.courseAccuracyDeg = 2
        f.isSimulated = false          // the OS flag means "spoofed by software"; `isSimulating` is our own
        var a = GPSIntegrityAssessment()
        a.state = .nominal
        a.at = f.timestamp
        a.horizontalAccuracyM = 5
        a.courseUsable = sample.groundSpeedKt >= 30
        a.speedUsable = true
        a.isMoving = sample.groundSpeedKt >= 5
        // verticalSpeedFpm is documented as a MEASURED quantity. Publishing the model's commanded rate
        // would make the on-screen VSI identically equal to the advisory it is supposed to be checked
        // against, so the one instrument that could disagree never would. Left nil on purpose.
        coord = sample.coord
        courseDeg = a.courseUsable ? sample.courseDegTrue : nil
        #if DEBUG
        if Self.forcedLost {
            f.timestamp = f.timestamp.addingTimeInterval(-120)
            a.reasons = [.fixStale]
            lastFix = f
            courseDeg = nil
            integrity = forced(a)
            return
        }
        #endif
        fix = f
        lastFix = f
        integrity = forced(a)
    }
}
