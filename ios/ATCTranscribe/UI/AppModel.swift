import Foundation
import SwiftUI
import Combine
import AVFoundation
import MapKit

/// Audio source choices in the UI's Source picker.
enum SourceKind: String, CaseIterable, Identifiable {
    case liveFeed = "Internet live feed"
    case stratux = "Stratux receiver"
    case obelisk = "Obelisk"
    case microphone = "Device microphone"
    case usbAudio = "USB audio"
    case replay = "Replay demo"
    var id: String { rawValue }
    /// Only the internet live feed needs a LiveATC stream link + frequency.
    var needsLink: Bool { self == .liveFeed }
    /// Cockpit-audio sources from a Stratux receiver (audio sidecar + on-board ADS-B/GPS).
    ///
    /// Deliberately NOT true for `.obelisk`. Both appliances serve the same audio sidecar, but
    /// only the Stratux carries ADS-B and GPS; this flag gates the traffic/GPS link, and letting
    /// the Obelisk set it would have the app polling endpoints that do not exist and reporting a
    /// receiver that is not there.
    var isStratux: Bool { self == .stratux }
    /// A cockpit appliance reached over its own Wi-Fi, streaming raw PCM from the
    /// `commsight-cockpit-audio` sidecar. Both kinds share `StratuxAudioSource`.
    var cockpitDevice: CockpitDeviceKind? {
        switch self {
        case .stratux: return .stratux
        case .obelisk: return .obelisk
        default: return nil
        }
    }
    /// In-cockpit live audio (mic / USB / Stratux / Obelisk) — grounds the corrector on the
    /// surrounding GPS vicinity rather than the typed "Airport context" field (which the internet
    /// feed uses, and which can be stale vs an in-cockpit feed). Replay has no location, so it
    /// grounds on neither.
    var isInCockpit: Bool {
        self == .microphone || self == .usbAudio || self == .stratux || self == .obelisk
    }
}

/// The view-model the console binds to. In **live** mode (launched with `--model-dir`)
/// it loads the converted model and drives a real `TranscriptionSession` — pressing
/// Start replays the bundled clips through the pipeline and live records appear. With no
/// model it falls back to **demo** mode (sample data) so the layout still renders.
///
/// Launch args (used for Simulator verification): `--theme <t>`, `--model-dir <path>`,
/// `--audio-dir <diagnostic_data>`, `--autostart`.
@MainActor
final class AppModel: ObservableObject {
    // FAILSAFE — declared FIRST so its initializer runs before any flight-state property below reads
    // UserDefaults. If the app was killed mid-test-bench, the persisted `atc.flightPlan` may be a
    // SANDBOX plan; this rewrites the real blobs from the snapshot breadcrumb before `airport` /
    // `flightPlan` / `aircraftProfiles` load them, so the sandbox can never surface as the real plan.
    private let diagnosticRecovered = FlightStateSnapshot.recoverIfInterrupted()

    /// The buried Clearance Test Bench is unlocked (Settings → tap the version 7×). Persisted so it
    /// stays available once found, but it never surfaces to a user who hasn't deliberately unlocked it.
    @Published var diagnosticsEnabled = UserDefaults.standard.bool(forKey: "atc.diagnosticsEnabled") {
        didSet {
            UserDefaults.standard.set(diagnosticsEnabled, forKey: "atc.diagnosticsEnabled")
            // The ranked off-field list is developer-only (see `showLZRisk`); its floating panel's
            // visibility persists, so locking diagnostics must take it down with the shading.
            if !diagnosticsEnabled { widgetStore.dismiss(.landable) }
        }
    }
    /// A test-bench session is live — drives the TEST MODE banner and gates the sandbox behavior.
    @Published var diagnosticActive = false
    /// The in-memory snapshot for a clean exit (the persisted breadcrumb is the crash backstop).
    private var diagnosticSnapshot: FlightStateSnapshot?
    /// The pilot's real hazard-banner dismissals, preserved across a bench session (transient
    /// in-memory state the persisted snapshot doesn't cover).
    private var diagnosticSavedDismissed: Set<String>?

    // UI theme — persisted so the app reopens in the same look (was resetting to cockpit each launch).
    @Published var theme: AppTheme =
        (UserDefaults.standard.string(forKey: "atc.theme").flatMap(AppTheme.init(rawValue:)) ?? .cockpit) {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "atc.theme") }
    }

    // Source controls — persisted so the app reopens to the input / LiveATC link / airport you left
    // on. The first-launch "default to Replay demo" still applies only when no source was ever saved.
    @Published var source: SourceKind =
        (UserDefaults.standard.string(forKey: "atc.source").flatMap(SourceKind.init(rawValue:)) ?? .liveFeed) {
        didSet {
            UserDefaults.standard.set(source.rawValue, forKey: "atc.source")
            if didFinishInit, source != oldValue {
                // Picking the Stratux receiver as the input implies wanting its link up — auto-enable
                // it (its own didSet persists, adds the sidebar widget, and re-syncs both providers).
                if source == .stratux, !stratuxEnabled { stratuxEnabled = true }
                // Switching to/from the Stratux receiver changes which traffic provider is active.
                syncTraffic()
                // Surface the Stratux link card in the sidebar when the receiver becomes the source, so
                // the connection state is visible without digging into the Add-widget menu.
                if source == .stratux, !widgets.contains(.stratux) { widgets.append(.stratux) }
            }
        }
    }
    @Published var streamURL = UserDefaults.standard.string(forKey: "atc.streamURL") ?? "" {
        didSet { UserDefaults.standard.set(streamURL, forKey: "atc.streamURL") }
    }
    @Published var airport = UserDefaults.standard.string(forKey: "atc.airport") ?? "" {
        didSet {
            UserDefaults.standard.set(airport, forKey: "atc.airport")
            // Recenter ADS-B only when the resolved COORDINATE changes — not on every keystroke of a
            // partial ident (which all resolve to nil), avoiding poll-task churn while typing. Clears
            // the old facility's traffic synchronously so geographically-wrong aircraft never linger.
            // NOTE: this recenters ADS-B only; the facility RAG/Whisper-prompt config is built once in
            // setupLive, so a mid-session airport change needs a Stop/Start to fully retarget the
            // corrector (pre-existing behavior, unchanged by ADS-B).
            // While the Stratux link is streaming, the airport coordinate doesn't drive traffic (the
            // receiver reports its own in-range aircraft via on-board GPS), so skip the clear/re-sync —
            // it would only blink the live Stratux traffic off for a refresh tick.
            if !stratuxTrafficSupplying,
               AirportCoordinates.coordinate(icao: airport) != AirportCoordinates.coordinate(icao: oldValue) {
                clearTraffic(); syncADSB()
            }
            if didFinishInit, airport != oldValue { refreshEFBGrounding() }   // L4: airport changed → rebuild grounding
        }
    }
    @Published var frequency = UserDefaults.standard.string(forKey: "atc.frequency") ?? "auto" {
        didSet { UserDefaults.standard.set(frequency, forKey: "atc.frequency") }
    }

    // Session state (forwarded from TranscriptionSession in live mode)
    @Published var status: SessionStatus = .idle
    @Published var detail = "Replay demo — press Start."
    @Published var sourceLabel = "Replay demo"
    @Published var records: [TranscriptRecord] = []
    @Published var stats = LatencyStats()
    @Published var inputLevel: Float = 0   // live audio level (0…1) for the input meter
    // True while a transmission is being transcribed (drives the "Transcribing…" indicator so a slow
    // model reads as working, not stalled); `transcribeStartedAt` drives its elapsed timer.
    @Published private(set) var transcribing = false
    @Published private(set) var transcribeStartedAt: Date?

    // Engine / device. `activeModel` (small/large) is persisted so the app reopens on the model you
    // left on, instead of always preferring the larger one — see the restore logic in `init`.
    @Published var activeModel = "small" {
        didSet { UserDefaults.standard.set(activeModel, forKey: "atc.activeModel") }
    }
    /// The whisper id being loaded during a swap (nil when idle). Drives the Settings picker's
    /// optimistic highlight + spinner and blocks a re-entrant switch; cleared on every swap exit.
    @Published var loadingModel: String?
    /// When the current (initial) model load began — drives the on-screen "loading…" elapsed timer so a
    /// long first load reads as progressing, not frozen. Set in `beginModelLoad`.
    @Published private(set) var modelLoadStartedAt: Date?
    /// Set when the speech model fails to load, so the UI can say *why* instead of a bare
    /// "model unavailable".
    @Published var modelLoadError: String?
    @Published var deviceLabel = "Neural Engine"
    @Published var measuredSpeed: Double? = 12.5   // real once the performance check runs (runProofOfLife)

    // Proof of life
    @Published var proofOfLife: ProofOfLifeResult?
    @Published var polRunning = false

    // Correction layer (ON by default — corrects spoken numbers/callsigns/phraseology out of the
    // box). `correctionEnabled` runs the fast inline tier (repetition collapse + deterministic
    // vocab/number fixer); `llmBackend` picks the slow-tier AI fixer (off / on-device llama.cpp on
    // the CPU / Apple Foundation Models). Defaults are persisted (keys mirror `atc.diarization`):
    // on / on-device / Balanced. The on-device fixer degrades to vocabulary-only until the GGUF
    // finishes downloading. Toggling either hot-swaps into the live session.
    @Published var correctionEnabled = (UserDefaults.standard.object(forKey: "atc.correctionEnabled") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(correctionEnabled, forKey: "atc.correctionEnabled"); rebuildCorrector(); rebuildLLM() }
    }
    @Published var llmBackend: LLMBackend =
        AppModel.defaultLLMBackend() {
        didSet {
            UserDefaults.standard.set(llmBackend.rawValue, forKey: "atc.llmBackend")
            if llmBackend != oldValue { rebuildLLM() }
        }
    }

    /// The AI-fixer backend to start with. An explicit user choice always wins; otherwise, on a
    /// device where Apple Intelligence is actually available, default to it (a ~3B on-device model
    /// vs the 0.5B llama.cpp fallback — the offline gold benchmark showed the 0.5B tier is
    /// net-neutral, so the larger model is the better default where it exists). Falls back to the
    /// on-device llama.cpp path everywhere else. The pipeline still degrades to vocabulary-only at
    /// runtime if the chosen backend turns out unavailable, so this is a safe preference, not a
    /// hard requirement.
    static func defaultLLMBackend() -> LLMBackend {
        if let saved = UserDefaults.standard.string(forKey: "atc.llmBackend").flatMap(LLMBackend.init(rawValue:)) {
            return saved
        }
        if foundationModelsAvailable() { return .foundation }
        return .local
    }

    /// Optional user-set URL of a larger remote "context fixer" model. When present, the on-device
    /// AI fixer runs first and this endpoint gets a second pass within the remaining latency budget
    /// (CascadeCorrector); empty = purely on-device. Read by `RemoteLLMCorrector.fromSettings`.
    @Published var remoteFixerURL = UserDefaults.standard.string(forKey: "atc.remoteFixerURL") ?? "" {
        didSet {
            let trimmed = remoteFixerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: "atc.remoteFixerURL")
            if didFinishInit, trimmed != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) { rebuildLLM() }
        }
    }

    /// True iff the remote URL would actually be USED (mirrors `RemoteLLMCorrector.fromSettings`'s
    /// transport policy: https anywhere, plain http only to a private/LAN host) — drives the
    /// Settings validity hint, so it never says "enabled" for an endpoint the factory drops.
    var remoteFixerURLValid: Bool {
        let t = remoteFixerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let u = URL(string: t) else { return false }
        return RemoteLLMCorrector.isEndpointAllowed(u)
    }

    // Confidence gate: only run the AI fixer when a transmission looks suspicious. `skipWhenConfident`
    // toggles the gate; `gateSensitivity` trades correction coverage against CPU savings (persisted).
    @Published var skipWhenConfident = (UserDefaults.standard.object(forKey: "atc.skipWhenConfident") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(skipWhenConfident, forKey: "atc.skipWhenConfident"); applyGate() }
    }
    @Published var gateSensitivity: GateSensitivity =
        (UserDefaults.standard.string(forKey: "atc.gateSensitivity").flatMap(GateSensitivity.init(rawValue:)) ?? .balanced) {
        didSet { UserDefaults.standard.set(gateSensitivity.rawValue, forKey: "atc.gateSensitivity"); applyGate() }
    }

    @Published var showSettings = false

    // Heading-bar view toggles: each collapsible strip below the heading bar (input controls,
    // diagnostics, flight plan, Stratux) is shown/hidden by its own heading-bar icon. Persisted so
    // the console reopens the way it was left; first launch shows only the Input bar (so a source can
    // be picked and started) with the rest collapsed for a clean, transcript-first screen. UI-only —
    // these gate visibility, never capture/pipeline behaviour.
    @Published var showInputBar = (UserDefaults.standard.object(forKey: "atc.bar.input") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showInputBar, forKey: "atc.bar.input") }
    }
    @Published var showDiagnosticsBar = UserDefaults.standard.bool(forKey: "atc.bar.diag") {
        didSet { UserDefaults.standard.set(showDiagnosticsBar, forKey: "atc.bar.diag") }
    }
    @Published var showFlightPlanBar = UserDefaults.standard.bool(forKey: "atc.bar.plan") {
        didSet { UserDefaults.standard.set(showFlightPlanBar, forKey: "atc.bar.plan") }
    }
    @Published var showStratuxBar = UserDefaults.standard.bool(forKey: "atc.bar.stratux") {
        didSet { UserDefaults.standard.set(showStratuxBar, forKey: "atc.bar.stratux") }
    }
    /// 3D realistic terrain on the Apple base layers — OPT-IN (default OFF). Default-on continuous 3D
    /// Metal terrain was the biggest map-alone heat source at launch; off by default keeps the map cool.
    @Published var terrain3DEnabled = UserDefaults.standard.bool(forKey: "atc.terrain3D") {
        didSet { UserDefaults.standard.set(terrain3DEnabled, forKey: "atc.terrain3D") }
    }
    /// Compatibility chart rendering (default OFF): forces the old per-tile WebP→PNG transcode instead of
    /// native WebP pass-through. Escape hatch in case a device ever renders blank FAA charts natively —
    /// costs battery, so it's off unless needed. The map remounts its tile overlays when this flips.
    @Published var chartCompatRendering = UserDefaults.standard.bool(forKey: "atc.chartCompat") {
        didSet { UserDefaults.standard.set(chartCompatRendering, forKey: "atc.chartCompat") }
    }

    // Airport directory personalization: starred favorites + a recently-viewed trail (any surface that
    // opens an airport records it via `noteAirportViewed`). Both bounded and persisted.
    @Published var favoriteAirports: [String] = UserDefaults.standard.stringArray(forKey: "atc.favAirports") ?? [] {
        didSet { UserDefaults.standard.set(favoriteAirports, forKey: "atc.favAirports") }
    }
    @Published var recentAirports: [String] = UserDefaults.standard.stringArray(forKey: "atc.recentAirports") ?? [] {
        didSet { UserDefaults.standard.set(recentAirports, forKey: "atc.recentAirports") }
    }

    func isFavoriteAirport(_ ident: String) -> Bool { favoriteAirports.contains(ident.uppercased()) }

    func toggleFavoriteAirport(_ ident: String) {
        let id = ident.trimmingCharacters(in: .whitespaces).uppercased()
        guard !id.isEmpty, id.count <= 8 else { return }                     // sanity bound (rule 7)
        if let i = favoriteAirports.firstIndex(of: id) { favoriteAirports.remove(at: i) }
        else { favoriteAirports = Array(([id] + favoriteAirports).prefix(50)) }
    }

    /// Record an airport the pilot actually LOOKED at (binder opened, directory row tapped, map card
    /// shown) — most recent first, deduped, capped.
    func noteAirportViewed(_ ident: String) {
        let id = ident.trimmingCharacters(in: .whitespaces).uppercased()
        guard !id.isEmpty, id.count <= 8 else { return }                     // sanity bound (rule 7)
        var r = recentAirports.filter { $0 != id }
        r.insert(id, at: 0)
        recentAirports = Array(r.prefix(12))
    }

    // Electronic Flight Bag: the filed flight plan (ForeFlight-style). Persisted as JSON; whenever
    // it changes, its context block is packed into the live correction layer (both LLM backends)
    // and saved. Edited LIVE in the flight-plan strip (`FlightPlanBar`) — there is no Save button,
    // the strip's debounced commits land here directly.
    @Published var flightPlan: FlightPlan? = FlightPlan.load() {
        didSet {
            if let fp = flightPlan { fp.save() } else { FlightPlan.clear() }
            pushFlightPlanContext()
            pushPlatePriming()             // prime the decode+corrector with the route's chart freqs/fixes
            // The persistent DOWNLOADS (the flight's chart packs and plates) must not fire for a
            // SANDBOX plan — a test-bench run would silently cache other airports' content on disk. The
            // real plan gets them on its normal edits; the bench restores without leaving a trace.
            if !diagnosticActive { flightPacker.planChanged(flightPlan); countLandabilityGap() }
            if didFinishInit, flightPlan != oldValue {
                refreshEFBGrounding()          // L4: plan changed → rebuild grounding
            }
            if didFinishInit {                 // a plan is an `eonetActive` input (route hazard alerts)
                syncEONET()
                syncTFRs()
                syncConvective()
                syncRadarCells()
                // Skip the dismissal reset in the sandbox — the bench preserves the pilot's real
                // dismissals across the whole session (see diagnosticBeginBench/EndBench).
                if flightPlan != oldValue, !diagnosticActive { hazardDismissedIDs.removeAll(); refreshHazardAlert() }
            }
            if flightPlan != oldValue { refreshTripStats() }   // strip's DIST/ETE/ETA/FUEL row
            reconcileActiveApproach()
            // Same invariant one level up: the ENGINE OUT strip must not outlive the course it claims.
            // Skipped in the sandbox for the same reason as the approach reconcile (the bench swaps
            // plans and restores them without snapshotting this).
            if didFinishInit, !diagnosticActive, flightPlan != oldValue { reconcileNRSTEngagement() }
        }
    }

    /// Keep `activeApproach` — which drives the strip's approach label and the ARMED MISSED button —
    /// tied to the approach the plan actually holds. The flight plan's `approachProcedure` is the single
    /// source of truth for "an approach is loaded"; when a re-file, a direct-to, or an endpoint edit
    /// drops or replaces it, a stale activeApproach would otherwise leave the strip showing an old
    /// approach and let the live MISSED button rewrite the current plan with a DIFFERENT approach's
    /// go-around. Clearing it here also disarms any staged missed for the approach that just left.
    private func reconcileActiveApproach() {
        // The clearance test bench swaps flightPlan to sandbox plans and restores them, and it does NOT
        // snapshot activeApproach — so, like the other didSet side-effects that guard on this exact
        // flag (prefetch, plate auto-pack, hazard-dismissal reset), reconcile must not run during a
        // bench replay or opening the bench would silently drop the pilot's live approach and disarm
        // the armed MISSED, leaving no trace after restore.
        guard !diagnosticActive else { return }
        guard let active = activeApproach else { return }
        let loaded = flightPlan?.approachProcedure
        let stillLoaded = loaded.map { $0.airport == active.airport && $0.ident == active.ident } ?? false
        guard !stillLoaded else { return }
        activeApproach = nil
        disarmMissedApproach()
    }

    // The pilot's saved aircraft (the strip's callsign box menu). Selecting one copies its
    // callsign/type into the filed plan — the plan remains the single source the EFB ownship gate
    // and corrector grounding read. Persisted as JSON (AircraftStore).
    @Published var aircraftProfiles: [AircraftProfile] = AircraftStore.load() {
        didSet { AircraftStore.save(aircraftProfiles) }
    }

    /// The ForeFlight-style trip overview for the filed route (DIST always; ETE/ETA/FUEL when the
    /// selected aircraft has performance numbers). Recomputed off-main whenever the plan changes.
    @Published private(set) var tripStats: TripStats?
    @Published private(set) var resolvedRoute: [ResolvedLeg] = []   // cached filed route (for the live GPS-bar ETAs)
    private var tripStatsEpoch = 0
    /// Drives the full-screen route map (`RouteMapSheet`) — the filed route, the selectable FAA chart
    /// layer, and live traffic. Transient (not persisted); opened from the flight-plan strip's Map
    /// button. An `eonetActive` input (the sheet shows hazards even when the home-map background is off).
    @Published var showRouteMap = false {
        didSet { if didFinishInit, showRouteMap != oldValue { syncEONET(); syncTFRs(); syncConvective(); syncRadarCells() } }
    }
    /// Debug/UI-test only: present the Airport Climate sheet on launch with synthetic data
    /// (`--demo-climate`). Not persisted; never set outside the launch-arg path.
    @Published var showDemoClimate = false

    /// The chart base layer the user last viewed (VFR sectional / IFR low / standard / satellite) so the
    /// map reopens where they left off; defaults to VFR sectional on first run. Read at view-init time via
    /// `savedChartLayer`; the map writes any switch back here.
    nonisolated static let chartLayerKey = "atc.chartLayer"
    nonisolated static var savedChartLayer: ChartLayer {
        // A `--chart-layer` launch arg (demo/screenshot only) frames the home map on that layer; otherwise
        // restore the last-used layer, defaulting to VFR sectional on first run.
        ChartLayer.launchOverride
            ?? UserDefaults.standard.string(forKey: chartLayerKey).flatMap(ChartLayer.init(rawValue:))
            ?? .sectional
    }
    @Published var chartLayer: ChartLayer = AppModel.savedChartLayer {
        didSet {
            UserDefaults.standard.set(chartLayer.rawValue, forKey: Self.chartLayerKey)
            // Record where we came FROM on every base change, not only when the toggle below did it.
            // Written here rather than in `toggleSmartBase` because a base picked in the layers menu or
            // the route sheet was previously never recorded at all: a pilot on IFR-low who tapped the
            // plate menu's Dark toggle twice landed on the SECTIONAL, because the fallback was the only
            // thing left to fall back to.
            if oldValue != chartLayer { previousChartLayer = oldValue }
        }
    }
    /// The base the pilot was on before the current one. In memory only: it describes this session's
    /// glance at a chart, and a "previous layer" restored from another session would be a claim about
    /// intent we do not have.
    private(set) var previousChartLayer: ChartLayer?

    // MARK: Home-screen map + floating widgets

    /// Recenter the home map here (a search result). Transient.
    @Published var mapFocus: Coord?
    /// A one-shot manual camera command from the map's side control bar (zoom in/out, center on ownship).
    /// Token-based so a repeated tap re-fires; the active engine consumes it by comparing the token.
    @Published var mapCommand: MapCommandRequest?
    private var mapCommandCounter = 0
    /// Fire a map camera command (from the side control bar). Bumps the token so the engine always re-applies.
    func sendMapCommand(_ kind: MapCommandKind) {
        mapCommandCounter += 1
        mapCommand = MapCommandRequest(token: mapCommandCounter, kind: kind)
    }
    /// A picked search result, drawn as a highlighted PULSING marker on the map REGARDLESS of layer toggles
    /// (so "nearby off" doesn't hide the thing you searched for). Cleared when its object card is dismissed
    /// or a different object is selected; a result the pilot files into the route persists via the route pins.
    @Published var searchHighlight: IdentifiedObject?
    /// One-shot "frame this map rect" request (e.g. a plate sent to the map frames the WHOLE plate so
    /// its corner controls arrive on-screen). Consumed + cleared by `ChartMapView` — never persists,
    /// so a map rebuild (thermal / route-map dismiss) can't re-frame over the pilot's own pan.
    @Published var mapFrameRect: MKMapRect?
    /// A plate PDF superimposed on the home map, placed exactly from the FAA's embedded georeference
    /// (georef-only — plates without one can't be overlaid); nil = none. See `PlateOverlayState`.
    @Published var plateOverlay: PlateOverlayState?
    /// Whether the plate menu (dropped from the top, overriding the console bar) is showing.
    @Published var showPlateMenu = false
    /// Which bottom-bar tab is showing (Map / Plates). Switched to `.map` when a plate is sent to
    /// the map so the pilot sees the overlay.
    @Published var selectedTab: RootTab = .map {
        didSet { if selectedTab == .map, oldValue != .map { retryMapLibreOnReturnToMap() } }
    }
    /// A transient one-shot: "open the Plates tab on this airport." Set by a map→Plates hand-off (or
    /// the `--start-tab plates <ICAO>` QA arg); `PlatesTabView` CONSUMES it (applies it, then clears it
    /// back to nil) so a repeat hand-off to the same airport still fires. nil = no pending request.
    @Published var platesAirport: String?

    /// The Flight Bag plate downloader (per-airport / route / region bundle downloads + cache stats).
    let plateBag = PlateBag()
    /// Minima read off the plates the pilot has already downloaded. Parsed once each, off the main actor.
    let minima = MinimaStore()
    /// Cold-temperature (snowflake) figures read off downloaded approach plates — an advisory, never a gate.
    let coldTemperature = ColdTemperatureStore()
    /// Item 28: the parsed IFR alternate-minimums booklet, per airport.
    let alternateMinima = AlternateMinimaStore()
    /// NOTAMs, per aerodrome. Needs an FAA developer key — see `NotamCredential`.
    let notams = NotamStore()
    /// Continuous device-GPS ownship (for a Stratux-less iPad) — the plate viewer starts/stops it and
    /// observes it directly. Preferred fallback after a valid Stratux fix (see `ownshipCoord`).
    let deviceLocation = DeviceLocation()
    /// Opt-in transcript logging — appends every transmission to a private on-device JSONL file
    /// (`Documents/atc-transcripts.jsonl`) for QA / the next fine-tuning round. Off by default; stays on
    /// device (never uploaded). Building/tearing down the store is deferred to `applyTranscriptLogging`.
    @Published var transcriptLoggingEnabled = (UserDefaults.standard.object(forKey: "atc.transcriptLog") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(transcriptLoggingEnabled, forKey: "atc.transcriptLog")
            applyTranscriptLogging()
        }
    }
    /// The opt-in transcript log store (nil when logging is off).
    private var transcriptLogStore: TranscriptLogStore?
    /// Republished GPS integrity verdict. `deviceLocation` is a NESTED ObservableObject, so it does not
    /// republish this parent (the Flight Bag C2 rule) — views that observe `AppModel` (the map engines,
    /// the threat banner) need it mirrored here explicitly.
    @Published private(set) var gpsIntegrity = GPSIntegrityAssessment()

    // MARK: GPS alerts
    //
    // ⚠️ AN ALERT IS ONLY WORDS. Nothing in the app may read these to decide whether to use GPS. A pilot
    // reported the banner coming on whenever the signal got bad, and the app then ceasing to use GPS. The
    // first is `GPSAlertPolicy`'s job; the second is why this section has no other readers than the screen.

    /// The alert the policy has open, silenced or not.
    @Published private(set) var gpsAlert: GPSAlert?
    /// The pilot chose Silence: no GPS alert for the rest of this flight, whatever comes and goes.
    @Published private(set) var gpsAlertsSilenced = false
    /// The Settings switch. Turning it on also ends a Silence, so there is one answer to "are they on?".
    @Published var gpsAlertsEnabled = (UserDefaults.standard.object(forKey: "atc.gps.alerts") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(gpsAlertsEnabled, forKey: "atc.gps.alerts")
            if gpsAlertsEnabled { gpsAlertsSilenced = false }
        }
    }
    /// The Precise Location note is said once. A precise fix arms it again.
    @Published private(set) var gpsPreciseNoteClosed = UserDefaults.standard.bool(forKey: "atc.gps.preciseNoteClosed") {
        didSet { UserDefaults.standard.set(gpsPreciseNoteClosed, forKey: "atc.gps.preciseNoteClosed") }
    }
    private var gpsAlertPolicy = GPSAlertPolicy()
    private var gpsGoodSky = false
    private var gpsAwaySince: Date?
    /// Away from the app for this long is another flight, and Silence was for the last one.
    nonisolated static let gpsSilenceEndsAwayS: TimeInterval = 4 * 3600
    /// Away for less than this is a glance at another app: the flight, and the loss being counted, go on.
    nonisolated static let gpsFlightEndsAwayS: TimeInterval = 120
    /// The time every GPS age is measured with. A test supplies its own.
    var gpsClock: () -> Date = { Date() }

    var gpsAlertsOn: Bool { gpsAlertsEnabled && !gpsAlertsSilenced }

    /// What the GPS banner shows, or nil for none.
    var gpsBanner: GPSBannerContent? {
        guard gpsAlertsOn else { return nil }
        #if DEBUG
        if deviceLocation.isSimulating, Self.forcedGPSAlert == nil { return nil }
        #else
        if deviceLocation.isSimulating { return nil }
        #endif
        if let gpsAlert { return .alert(gpsAlert) }
        let approximate = gpsIntegrity.isApproximate && !stratuxOwnshipTrusted
        return approximate && !gpsPreciseNoteClosed ? .preciseLocationOff : nil
    }

    var showsGPSIntegrityBanner: Bool { gpsBanner != nil }

    /// X on the GPS banner. The same alert does not come back for a signal that comes and goes.
    func dismissGPSIntegrityBanner() {
        if gpsBanner == .preciseLocationOff { gpsPreciseNoteClosed = true; return }
        gpsAlertPolicy.close()
        gpsAlert = nil
    }

    func silenceGPSAlerts() {
        gpsAlertPolicy.noteSilenced()
        gpsAlertsSilenced = true
    }

    /// The device position stepped away from the flight path and has not come back, and it is the one in use.
    var isGPSDisplaced: Bool { !stratuxOwnshipTrusted && gpsIntegrity.displacedM != nil }

    func turnGPSAlertsOn() { gpsAlertsEnabled = true }

    /// How wide the fixes still coming in are, when they are too wide to be from satellites. They count as no GPS,
    /// and the app uses them all the same, so the banner may not say that nothing is coming in.
    var gpsRoughM: Double? {
        guard freshStratuxGPS == nil, let f = liveDeviceFix,
              f.horizontalAccuracyM > gpsAlertPolicy.config.noGPSAccuracyM else { return nil }
        return f.horizontalAccuracyM
    }

    /// Feed the policy what the best source says now. Not while the app is away: nobody is watching.
    private func updateGPSAlert(now: Date) {
        guard gpsAwaySince == nil else { return }
        if deviceLocation.isSimulating || (gpsIntegrity.isApproximate && !stratuxOwnshipTrusted) {
            gpsAlertPolicy.forgetFlight()      // a desk tool, or a position iOS blurs on purpose
        } else {
            let displaced = isGPSDisplaced && gpsIntegrity.state == .suspect
            gpsAlertPolicy.update(live: gpsAlertSource(), goodSky: gpsGoodSky, displaced: displaced,
                                  unproven: !stratuxOwnshipTrusted && gpsIntegrity.isJumpUnproven,
                                  unresolved: isGPSDisplaced, now: now)
            if !isGPSDisplaced, gpsAlertPolicy.hasLanded { endGPSFlight(keepsSilence: gpsAlertPolicy.isSilenceForNextFlight) }
        }
        #if DEBUG
        let shown = Self.forcedGPSAlert ?? gpsAlertPolicy.current
        #else
        let shown = gpsAlertPolicy.current
        #endif
        if gpsAlert != shown { gpsAlert = shown }
    }

    /// Silence, and a position that stepped away, were for the flight that is now over.
    private func endGPSFlight(keepsSilence: Bool = false) {
        if gpsAlertsSilenced, !keepsSilence { gpsAlertsSilenced = false }
        gpsAlertPolicy.startAfresh()
        deviceLocation.forgetDisplacement(now: gpsClock())
    }

    /// The pilot has checked the position against something else. Their word ends the doubt.
    func confirmGPSPosition() {
        deviceLocation.forgetDisplacement(now: gpsClock())
        gpsAlertPolicy.close()
        gpsAlert = nil
    }

    private func gpsAlertSource() -> GPSAlertPolicy.Live? {
        if let s = freshStratuxGPS, let at = stratuxGPSAt {
            let ground = s.coordinate.flatMap { TerrainElevation.shared.elevationM(at: $0) }
            let agl = s.altMSLft.flatMap { ft in ground.map { ft - $0 * GPSReadout.mToFt } }
            return .init(at: at, speedKt: s.groundSpeedKt, aboveGroundFt: agl, isOwnReceiver: false)
        }
        guard let f = liveDeviceFix, f.horizontalAccuracyM <= gpsAlertPolicy.config.noGPSAccuracyM else { return nil }
        // A speed good to 20 kt still tells flying from taxiing, though not a wind.
        let isRoughlyRight = f.speedAccuracyMps.map { $0 <= 10 } ?? true
        return .init(at: f.timestamp, speedKt: isRoughlyRight ? f.groundSpeedKt : nil,
                     aboveGroundFt: aglResult.reading?.aglFt, isStill: gpsIntegrity.isMoving == false,
                     isOwnReceiver: !f.isFromAccessory)
    }

    #if DEBUG
    /// `--force-gps-alert lost|interference|false` opens one banner, to look at it.
    private static let forcedGPSAlert: GPSAlert? = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--force-gps-alert"), i + 1 < a.count else { return nil }
        return ["lost": .lost, "interference": .interference, "false": .falsePosition][a[i + 1]]
    }()
    #endif

    /// "2 min" while the position shown is the last one received, else nil. Published because a position grows
    /// old in silence: when a receiver stops, nothing else tells the screen.
    @Published private(set) var gpsLastKnownAge: String?

    /// Every few seconds, and at each fix.
    func refreshGPSStatus() {
        updateGPSAlert(now: gpsClock())
        let r = gpsReadout
        let age = r.isLastKnown ? r.at.map { GPSStatusText.age(since: $0, now: gpsClock()) } : nil
        if gpsLastKnownAge != age { gpsLastKnownAge = age }
    }

    /// A Stratux that stops, on an iPad with no GPS of its own, has no other clock watching it.
    private func startGPSStatusTimer() {
        let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.refreshGPSStatus(); self.ageTraffic() }   // scheduled below on the main run loop
        }
        t.tolerance = 1
    }
    /// The widened last fix behind `gpsIntegrity` (altitudes, velocity uncertainties, geoid undulation).
    @Published private(set) var gpsFix: DeviceFix?
    /// Height above the bundled terrain grid for the current fix — `.unavailable` with a stated reason
    /// whenever it can't be computed honestly (no coverage, no GPS altitude, accuracy too poor).
    @Published private(set) var aglResult: AGLResult = .unavailable(.noAltitude)
    /// PREDICTED constellation geometry from the bundled almanac. Recomputed on a slow cadence — the
    /// satellites move over minutes, not seconds, and this is trigonometry over 32 SVs, not a free ride.
    @Published private(set) var predictedSky: [PredictedSatellite] = []
    @Published private(set) var predictedDOP: PredictedDOP?
    /// Jamming-vs-spoofing verdict layered on the integrity monitor. Interference is only claimed when
    /// the predicted geometry can rule geometry OUT as the explanation.
    @Published private(set) var gpsThreat = GPSThreatAssessment()
    /// The bundled almanac (parsed once at launch; empty when the resource is missing).
    private(set) var almanac: [GPSAlmanacEntry] = []
    private var lastSkyComputeAt: Date?
    private var lastSkyComputeCoord: Coord?
    /// Lifetime subscriptions for the integrity mirror — never torn down on a session swap.
    private var gpsCancellables: Set<AnyCancellable> = []
    private var plateCancellables: Set<AnyCancellable> = []
    /// Shared frame counter the MapLibre map bumps per rendered frame; the battery sampler deltas it into
    /// map fps (to tell an idle map compositing continuously from a paused one). NOT @Published — reading it
    /// per frame must never re-render a view.
    let renderMeter = MapRenderMeter()
    /// Flight recorder (breadcrumb + metrics) and the logbook it saves finished flights to. Nested stores
    /// (same pattern as widgetStore/deviceLocation) — observers subscribe to them directly.
    /// ⚠️ INJECTABLE FOR TESTS ONLY, and it has to be. A default-constructed `FlightRecorder`
    /// reads and writes the app's real Application Support folder, so any test touching an `AppModel`
    /// shares one directory with a pilot's in-progress flight — the exact hazard `FlightRecorder.init`
    /// warns about. A test that wants recorder behaviour passes its own temp-directory recorder.
    let flightRecorder: FlightRecorder
    let logbook: Logbook                      // injectable for the same reason
    let rainViewer = RainViewerService()      // live precipitation-radar tiles for the weather-radar layer
    let windAloft = WindAloftService()        // GFS winds aloft for the animated wind-particle overlay
    /// A just-finished flight awaiting the save-to-logbook prompt (drives the SaveFlightSheet). Transient.
    @Published var pendingLoggedFlight: LoggedFlight?

    /// The one thing the app is currently SAYING — see `TransientMessage`. nil most of the time.
    @Published private(set) var transientMessage: TransientMessage?
    private var transientMessageTask: Task<Void, Never>?

    /// Say something once, then forget it.
    ///
    /// ⚠️ ONE SLOT, NO QUEUE, AND THE NEWEST WINS. A queue would make a pilot wait out stale
    /// sentences to reach the current one, and in a cockpit the latest fact is the only one worth
    /// the screen — a dropped message costs less than a backlog. It is also what keeps this bounded
    /// (rule 2): there is exactly one message and one timer, however fast something calls it.
    ///
    /// ⚠️ NOT FOR ANYTHING REQUIRING AN ANSWER. It leaves on a timer; a decision must not.
    func say(_ text: String, icon: String = "info.circle", tone: TransientMessage.Tone = .neutral) {
        guard !text.isEmpty else { return }                               // param check (rule 7)
        let m = TransientMessage(text: text, icon: icon, tone: tone)
        transientMessageTask?.cancel()
        transientMessage = m
        transientMessageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(m.visibleSec * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // Only clear if it is still OUR message: a newer `say` already replaced the slot and
            // owns its own timer, and clearing here would cut that one short.
            guard let self, self.transientMessage?.id == m.id else { return }
            self.transientMessage = nil
        }
        assert(transientMessage != nil, "say: nothing published")
        assert(transientMessageTask != nil, "say: no dismissal scheduled")
    }

    func dismissTransientMessage() {
        transientMessageTask?.cancel()
        transientMessageTask = nil
        transientMessage = nil
    }
    private var deviceGPSPausedForBackground = false   // GPS was running when we backgrounded → resume on foreground
    /// Download the filed flight's charts and plates without being asked (see `FlightPacker`).
    @Published var autoPackFlightBag = (UserDefaults.standard.object(forKey: "atc.autoPackBag") == nil
        || UserDefaults.standard.bool(forKey: "atc.autoPackBag")) {
        didSet {
            UserDefaults.standard.set(autoPackFlightBag, forKey: "atc.autoPackBag")
            guard autoPackFlightBag != oldValue else { return }
            Task { if autoPackFlightBag { await flightPacker.packAgain() } else { await flightPacker.refresh() } }
        }
    }
    /// Opened from the notice that the flight is not packed.
    @Published var showFlightBag = false
    /// The one-time offer to download every US chart, while it is on screen.
    @Published var fullChartOffer: FullChartOffer?
    private var offeringFullCharts = false
    /// QA-arg one-shot: present the Flight Bag when the Plates tab first appears (`--flight-bag`).
    @Published var showFlightBagOnLaunch = false
    /// QA-arg one-shot: a plate PDF to auto-open full-page in the Plates viewer (`--preview-plate-full`).
    @Published var previewPlatePdf: String?

    /// A coded procedure (approach/SID/STAR) drawn as a georeferenced overlay on the home map; nil = none.
    @Published var previewedProcedure: CIFPProcedure? {
        didSet { if didFinishInit, previewedProcedure?.id != oldValue?.id { resolvePreviewedProcedure() } }
    }
    /// The previewed procedure's resolved legs (georeferenced overlay). Resolved ONCE off-main when
    /// `previewedProcedure` changes (L8), instead of MapHostView re-scanning CIFP (SQLite) on every
    /// SwiftUI re-render — the live-data storm made that run many times a second.
    @Published private(set) var previewedProcedureLegs: [ResolvedLeg] = []
    private var previewEpoch = 0
    /// Drives the map search sheet (top-bar magnifying glass). Transient.
    @Published var showMapSearch = false
    @Published var showDownloads = false
    /// Compact-width NRST presentation (iPhone): the panel rides a sheet there — there is no floating
    /// canvas on compact. Transient, mirrors `showMapSearch`.
    @Published var showNRSTSheet = false

    // NRST (engine-out nearest airports). The assessment is TRANSIENT and recomputed while the panel
    // is open (view-driven .task loop) — never persisted, never shown stale: no trusted position or
    // altitude wipes it rather than letting an old ranking linger (freshness is re-checked at the
    // read site, same doctrine as traffic). `nrstEngagement` holds the pre-engage plan snapshot so
    // the one destructive route edit in the app that skips a confirm alert is the one that can be
    // un-done with a single tap — and it PERSISTS, because that undo is the thing standing in for the
    // confirm alert (see NRSTEngagement).
    @Published private(set) var nrstAssessment: NRSTAssessment?
    @Published private(set) var nrstEngagement: NRSTEngagement? {
        didSet {
            guard didFinishInit else { return }
            if let e = nrstEngagement { e.save() } else { NRSTEngagement.clear() }
        }
    }
    /// False when the airport database could not be queried at all (missing / corrupt cycle). Kept
    /// separate from "no candidates" so the panel can never present a data failure as the fact that
    /// nothing is reachable.
    @Published private(set) var nrstDatabaseAvailable = true
    /// Why there is no ranking, when the reason is the ownship state rather than the search. Modelled
    /// explicitly (mirroring `AGLUnavailable`) because these need different words: one clears itself in
    /// seconds, the other may never clear on this receiver.
    enum NRSTBlocked: String, Equatable { case noPosition, noAltitude }
    @Published private(set) var nrstBlocked: NRSTBlocked?
    /// Serializes refreshes: one detached compute at a time, so the background terrain instance is
    /// never faulted from two threads (see `nrstTerrain`).
    private(set) var nrstRefreshInFlight = false
    /// Counts the times the ranking was dropped, so a pass that began before one cannot put it back.
    private var nrstEpoch = 0
    /// A refresh was asked for while a pass was running; it runs next if that pass was thrown away.
    private var nrstWaitingWeather: [String: NRSTWeather]?
    /// Last altitude the merged GPS actually reported, for the carry-forward in `resolveNRSTAltitude`.
    /// Deliberately NOT persisted: an altitude from a previous session is not a fallback, it is fiction.
    private var lastKnownAltitude: (ftMSL: Double, at: Date)?
    /// The approach that was ARMED when the pilot engaged NRST, held so Restore is a real undo.
    ///
    /// `engageNRST` re-anchors the plan at present position and drops the loaded procedures — which the
    /// `flightPlan` didSet correctly reads as "no approach is loaded any more", so `reconcileActiveApproach`
    /// clears `activeApproach` and disarms the missed. Restoring the PLAN did not undo that, because the
    /// reconcile is one-way: it only ever clears. The pilot who tapped DIRECT and then Restore got their
    /// filed route back with the approach silently un-armed — no published holds drawn, no ARMED MISSED —
    /// and nothing on screen saying so. An engine that quits and catches again is exactly when that
    /// matters, because the approach they are going back to is the one they are about to fly.
    ///
    /// In memory only, deliberately (unlike `NRSTEngagement`, which is persisted). Re-arming an approach
    /// after a process death, from a snapshot the pilot never saw taken, asserts more than we know; the
    /// plan still restores in that case and the approach is simply not re-armed, as today.
    private var nrstPriorApproach: ActiveApproach?

    // Electronic Flight Bag automation (Phase 4, suggest-and-confirm). A finished CONTROLLER transmission
    // addressed to the pilot's own aircraft is parsed into at most one pending suggestion; NOTHING changes
    // until the user taps Accept. `efbSuggestionsEnabled` lets the pilot silence the chips entirely.
    @Published var efbSuggestion: EFBSuggestion?
    @Published var efbSuggestionsEnabled = (UserDefaults.standard.object(forKey: "atc.efbSuggestions") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(efbSuggestionsEnabled, forKey: "atc.efbSuggestions") }
    }
    // ForeFlight hand-off: send the amended plan to ForeFlight via its offline URL scheme (and a
    // Garmin .fpl share from the flight bag). `foreflightEnabled` is the pilot's master switch;
    // `foreflightInstalled` re-probes the scheme on each read so installing/removing ForeFlight
    // mid-session is picked up on the next render (the query is a cheap LaunchServices lookup) —
    // iOS reports installed-or-not only (never whether ForeFlight is RUNNING), and the probe
    // requires the LSApplicationQueriesSchemes entry in Info.plist.
    @Published var foreflightEnabled = (UserDefaults.standard.object(forKey: "atc.foreflight") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(foreflightEnabled, forKey: "atc.foreflight") }
    }
    var foreflightInstalled: Bool {
        URL(string: ForeFlightExport.scheme + "://").map { UIApplication.shared.canOpenURL($0) } ?? false
    }
    /// True when the EFB chip should offer the one-tap "Accept ➔ ForeFlight" action.
    var offersForeFlight: Bool { foreflightEnabled && foreflightInstalled }
    private var lastEFBRecordID: UUID?
    private var efbCancellable: AnyCancellable?
    private var deviceCoordCancellable: AnyCancellable?   // re-centers online ADS-B as the aircraft moves
    private var windFieldCancellable: AnyCancellable?     // re-runs the storm alert when a wind field lands
    /// Cached EFB command grounding (fixes/airports/SIDs/STARs), keyed on the (airport ident, plan)
    /// it was built for, so `interpretForEFB` doesn't hit CIFP (SQLite) on the main actor per
    /// transmission (L4). Rebuilt off-main by `refreshEFBGrounding` on the setupLive commit and on
    /// airport / flight-plan changes; the epoch discards a superseded async build.
    private var efbGroundingCache: (ident: String, plan: FlightPlan, grounding: ATCCommandParser.Grounding)?
    private var efbGroundingEpoch = 0
    /// Subscriptions mirroring the CURRENT session's published state into the UI. Torn down and
    /// rebuilt on every model swap (L5 remediation): the old `.assign(to: &$…)` bindings were never
    /// cancelled, so a swapped-out session's late `.stopped` publish clobbered the new session's
    /// status. Cleared before rewiring in `setupLive`.
    private var sessionCancellables: Set<AnyCancellable> = []

    /// A search result / programmatic selection: drop a pulsing highlight on it, center the map, and open
    /// its info panel. The highlight makes the searched thing visible even when its map layer is off.
    func selectMapObject(_ o: IdentifiedObject) {
        // Search results are built with onRoute:false — recompute real membership so the card offers
        // "Remove from route" correctly and the clear-logic knows a filed result should persist as a pin.
        let obj = IdentifiedObject(kind: o.kind, ident: o.ident, coord: o.coord,
                                   onRoute: flightPlan?.contains(o.ident) ?? false,
                                   airspace: o.airspace, traffic: o.traffic, hazard: o.hazard,
                                   tfr: o.tfr, airwayArea: o.airwayArea)
        searchHighlight = obj
        mapFocus = o.coord
        widgetStore.mapProbe = MapProbeResult(id: "sel-\(obj.id)", objects: [obj])
    }

    /// Remove the pulsing search highlight (its card was dismissed or another object selected). A result
    /// the pilot filed into the route stays visible on its own as a route waypoint pin.
    func clearSearchHighlight() { searchHighlight = nil }

    // MARK: - Plate overlay (superimpose an approach plate on the map — reference aid)

    /// Superimpose a plate on the home map, auto-aligned to scale/position/rotation from its FAA
    /// embedded georeference (`PlateGeoref.lookup`). The pilot can only adjust opacity via the
    /// `PlateControlBar` — the caption still asks them to verify before use. Rendering page 1 is a
    /// one-time cost on this explicit tap. No-op if the plate has no georeference (schematic
    /// SIDs/STARs/minimums — their send-to-map buttons are hidden) or the PDF is unreadable.
    ///
    /// Returns false, and says why on screen, when nothing was put on the map.
    @discardableResult
    func overlayPlate(_ proc: AirportProcedure, airport: String, pdf: URL) -> Bool {
        // The name and the placement come from `proc`, the picture from `pdf`. One chart's page at another
        // chart's position is the worst thing this can draw, so a page that is not `proc`'s own is refused.
        guard pdf.lastPathComponent == PlateStore.localURL(proc)?.lastPathComponent else {
            say("That page is not \(proc.name), so it was not placed on the map.",
                icon: "doc.badge.ellipsis", tone: .warn)
            return false
        }
        guard let img = PlateImageRenderer.firstPageImage(pdfURL: pdf) else {
            say("This plate file could not be opened. Clear the plate cache and download it again.",
                icon: "doc.badge.ellipsis", tone: .warn)
            return false
        }
        let aspect = Double(img.size.width / max(img.size.height, 1))
        // Georef-only by design: the placement comes from the georeference table and there is no manual
        // move/scale UI. A plate with no georef entry — a SID, STAR or minimums page, which is
        // schematic and not to scale — deliberately does NOT overlay; the send-to-map buttons are
        // hidden for those, so this guard is defence in depth. Do NOT add a hand-placed fallback back.
        //
        // Airport diagrams DO overlay, as of the fitted half of the table (Tools/build_apd_georef.py).
        // Theirs is not the FAA's own embedded transform — the FAA publishes none for diagrams — but a
        // fit to the runways the chart draws, gated on evidence that did not go into the fit, median
        // residual 2.9 m. See the header of `PlateGeoref`.
        guard let g = PlateGeoref.lookup(pdf: proc.pdf) else {
            say("This plate cannot be placed on the map.", icon: "map", tone: .warn)
            return false
        }
        showPlateMenu = false
        plateOverlay = PlateOverlayState(name: proc.name, airport: airport, pdf: proc.pdf, image: img,
                                         imageAspect: aspect,
                                         centerLat: g.centerLat, centerLon: g.centerLon,
                                         widthMeters: g.widthMeters, rotationDeg: g.rotationDeg,
                                         opacity: 0.7)
        // Night theme: a white FAA plate is a dark-adaptation blast — default new overlays to the
        // inverted page (the corner menu still toggles back; togglePlateInvert owns the async raster).
        if theme == .night { togglePlateInvert() }
        // Frame the WHOLE plate (not just its center): the gear button rides the plate's top-right
        // corner, so the plate must arrive fully on-screen for its control to be visible.
        mapFrameRect = PlatePlacement.boundingMapRect(centerLat: g.centerLat, centerLon: g.centerLon,
                                                      widthMeters: g.widthMeters,
                                                      heightMeters: PlatePlacement.heightMeters(
                                                          widthMeters: g.widthMeters, imageAspect: aspect),
                                                      rotationDeg: g.rotationDeg)
        selectedTab = .map   // send-to-map may fire from the Airports ⓘ sheet — show the map, not a stranded plate (L14)
        ensureMinimaForActiveApproach()        // this plate may have just been downloaded
        return true
    }
    /// Packs the filed flight's charts and plates, and says how it stands. Views observe it directly.
    private(set) lazy var flightPacker = FlightPacker(library: .shared, bag: plateBag, hooks: .init(
        automatic: { [weak self] in self.map { $0.autoPackFlightBag && !$0.diagnosticActive } ?? false },
        inFlight: { [weak self] in self?.movingLikeAFlight ?? false }))

    func clearPlateOverlay() { plateOverlay = nil; showPlateMenu = false }

    /// Flip the base chart between the decluttered night base and whatever the pilot had before.
    ///
    /// Exposed from the PLATE menu because under a plate the base is context, not content: the reason to
    /// want it is that a sectional's ink fights the approach chart's. Remembering the previous layer makes
    /// it a MODE on this plate — one tap in, one tap back — instead of a one-way trip that leaves the
    /// pilot to remember which base they were on.
    func toggleSmartBase() {
        // Coming BACK lands on the base actually in use before Dark — whichever way it was chosen — and
        // only falls back to the sectional when this is the first base change of the session. Never
        // returns to `.smartDark` itself, which would make the control a no-op.
        if chartLayer == .smartDark {
            let back = previousChartLayer ?? .sectional
            chartLayer = (back == .smartDark) ? .sectional : back
        } else {
            chartLayer = .smartDark
        }
        assert(chartLayer != .smartDark || previousChartLayer != .smartDark,
               "toggleSmartBase left nothing to come back to")
        Haptics.impact(.light)
    }
    /// Floor at `plateMinOpacity` — a plate must never fade to invisible, or the pilot can forget one is
    /// still overlaid on the map.
    static let plateMinOpacity = 0.15
    func setPlateOpacity(_ v: Double) { plateOverlay?.opacity = min(max(v, Self.plateMinOpacity), 1) }

    /// Toggle the plate's colour inversion (dark-cockpit night view). The inverted page is rendered once,
    /// off the main actor (a full-page CoreImage raster), then cached on the state so later toggles are free.
    func togglePlateInvert() {
        guard var s = plateOverlay else { return }
        if !s.inverted, s.invertedImage == nil {
            let base = s.image
            let pdf = s.pdf                              // pin the plate identity: a DIFFERENT plate may be
            let geoKey = s.geoKey                        // overlaid before this off-main raster finishes —
            Task { @MainActor [weak self] in            // if so, drop the stale result (don't paint plate
                let inv = await Task.detached(priority: .userInitiated) { PlateImageRenderer.inverted(base) }.value
                guard var s2 = self?.plateOverlay, s2.pdf == pdf, s2.geoKey == geoKey,   // A's raster onto B)
                      s2.invertedImage == nil else { return }
                s2.invertedImage = inv; s2.inverted = (inv != nil); self?.plateOverlay = s2
            }
            return
        }
        s.inverted.toggle(); plateOverlay = s
    }

    /// "View full page" — hand the overlaid plate off to the Plates tab and open it there (mirrors the
    /// map airport-card hand-off): seed the airport, mark the plate to auto-open, switch to the tab.
    func openPlateFullPage() {
        guard let s = plateOverlay else { return }
        showPlateMenu = false
        platesAirport = s.airport
        previewPlatePdf = s.pdf
        selectedTab = .plates
    }

    /// Resolve the previewed procedure's legs to plottable coordinates OFF the main actor (L8), then
    /// publish them once — instead of MapHostView re-scanning CIFP on every re-render. Epoch-guarded
    /// so a rapid preview change discards a superseded resolve; legs are statically bounded (rule 2).
    private func resolvePreviewedProcedure() {
        previewEpoch += 1
        let epoch = previewEpoch
        guard let procID = previewedProcedure?.id else { previewedProcedureLegs = []; return }
        Task.detached { [weak self] in
            let legs = CIFP.legs(procedureID: procID).prefix(256).compactMap { leg in
                // `role` carried for symmetry with ProcedureRoute, not for effect: previewed legs reach
                // only the classic MKMapView engine's dashed preview, which draws its own annotations.
                leg.coord.map { ResolvedLeg(ident: leg.fix, kind: .waypoint, coord: $0, role: leg.role) }
            }
            await MainActor.run { [weak self] in
                guard let self, self.previewEpoch == epoch else { return }
                self.previewedProcedureLegs = Array(legs)
            }
        }
    }

    /// Map overlay toggles shared by the always-on home map and the top-bar layers menu. Persisted.
    @Published var showAirspace = (UserDefaults.standard.object(forKey: "atc.map.airspace") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showAirspace, forKey: "atc.map.airspace") }
    }
    /// Live GPS bar pinned above the bottom tab bar (app-wide, semitransparent). Persisted, DEFAULT ON:
    /// it carries the ALT / AGL / GS / TRK readouts, and while it defaulted off the AGL feature was
    /// invisible unless the pilot found the toggle buried in the Map tab's Widgets menu.
    @Published var showGPSBar = (UserDefaults.standard.object(forKey: "atc.gpsBar") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showGPSBar, forKey: "atc.gpsBar") }
    }
    @Published var showNearby = (UserDefaults.standard.object(forKey: "atc.map.nearby") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showNearby, forKey: "atc.map.nearby") }
    }
    /// Enroute airways (V/J/T/Q, from the bundled CIFP) drawn as tappable lines — default ON like the
    /// other context layers; zoom-gated in the map so a continent view stays clean.
    @Published var showAirways = (UserDefaults.standard.object(forKey: "atc.map.airways") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showAirways, forKey: "atc.map.airways") }
    }
    /// DECLUTTER: suppress the enroute furniture — airways and off-route navaids/fixes — on any base.
    ///
    /// A MASK, not a preset. It writes NOTHING to the nine layer toggles above, so there is no state to
    /// restore and "reset" is simply switching it back off: a pilot who declutters, then changes one
    /// layer by hand, then un-declutters, gets exactly the set they had plus their edit. A preset that
    /// wrote nine `false`s would also be a trap on relaunch — and "restore defaults" would be wrong
    /// outright here, because the defaults are not the pilot's set (airspace/nearby/airways/TFRs default
    /// ON, radar/wind/smoke/hazards/traffic default OFF), so a pilot flying with wind up and airways
    /// down would have "reset" silently invert both.
    ///
    /// It composes with `.smartDark` rather than duplicating it: that base forces the same suppression
    /// on regardless, so turning this off under it changes nothing.
    ///
    /// ⚠️ WHAT IT CANNOT DO. On the FAA raster bases this is largely INERT, and that is a property of
    /// the charts, not a bug: V-routes, VOR roses, intersections and airspace blocks are printed into
    /// the tile pixels. Suppressing the app's thin vector duplicate leaves the printed original. It does
    /// the whole job on `.satellite`, which has no printed chart under it. That is exactly why the
    /// shipped decluttered mode is a non-raster BASE and not a filter.
    ///
    /// It never touches a hazard. Airspace stays — a Class B shelf is a constraint on where the aircraft
    /// may legally be, not furniture — and so do TFRs, traffic, weather, terrain, the route and ownship.
    @Published var declutter = (UserDefaults.standard.object(forKey: "atc.map.declutter") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(declutter, forKey: "atc.map.declutter") }
    }
    /// Map ENGINE selector: the new MapLibre GPU/globe renderer (default) vs the classic MKMapView chart.
    /// Persisted. Default ON = MapLibre is the primary Map-tab map; flipping OFF falls back to the fully
    /// featured MKMapView map (a one-tap safety net while MapLibre's on-device behaviour is being proven +
    /// the A/B battery lever). Only consulted in a MapLibre-linked build (MapHostView `#if canImport`).
    @Published var useMapLibreMap = (UserDefaults.standard.object(forKey: "atc.map.engine.maplibre") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(useMapLibreMap, forKey: "atc.map.engine.maplibre"); mapLibreRenderFailed = false }
    }
    /// SESSION-ONLY (not persisted): set when the MapLibre map draws zero frames (the MLNMapView blank-until-
    /// scene-refresh condition) so the Map tab falls back to the classic map for the rest of this launch — the
    /// pilot is never left with a blank chart. Cleared on relaunch (retries MapLibre) or on an explicit toggle.
    @Published var mapLibreRenderFailed = false
    /// Bounded MapLibre re-arms after a render-stall fallback (per launch): a genuine blank-until-scene-refresh
    /// dormancy self-heals instead of stranding the CPU-hungry classic map all flight. The build-71 flight
    /// proved the OLD design stranded `mk(stalled)` for a whole 6-hour session — the only re-arm was gated
    /// behind a background→foreground transition a foregrounded cockpit session never produces. Now ALSO
    /// re-armed on every return to the Map tab (a fresh coordinator is built then anyway), which is the common
    /// gesture; the budget is generous and resets each foreground.
    private static let mapLibreRetryBudget = 5
    private var mapLibreRetriesLeft = mapLibreRetryBudget

    /// Bumped to force a fresh MapLibre coordinator without leaving MapLibre. Part of the map's `.id`.
    @Published private(set) var mapLibreRemountToken = 0

    /// A render stall REMOUNTS MapLibre first, and only falls back to the classic map once the retry
    /// budget is spent.
    ///
    /// The stall signal fires for transient reasons — a loopback-port bind that lost a race, a style
    /// load that failed once — and the old handler treated every one of them as terminal. That silently
    /// swapped the globe for a live MKMapView mid-flight, with its own CLLocationManager, on a map the
    /// pilot had not touched and had not chosen. A remount fixes the transient case in one frame; the
    /// eventual fallback is still there for a genuinely broken MapLibre, because the one outcome we
    /// must never produce is a pilot holding a blank chart.
    func handleMapRenderStall() {
        guard useMapLibreMap, !mapLibreRenderFailed else { return }
        guard mapLibreRetriesLeft > 0 else {
            mapLibreRenderFailed = true
            NSLog("Obelisk: MapLibre render stalled with no retries left — falling back to the classic map")
            return
        }
        mapLibreRetriesLeft -= 1
        mapLibreRemountToken &+= 1
        NSLog("Obelisk: MapLibre render stalled — remounting (%d retries left)", mapLibreRetriesLeft)
    }

    /// Returning to the Map tab rebuilds a fresh MapLibre coordinator, so a cold-launch stall that stranded us
    /// on the classic map should get a fresh attempt here — the re-mount runs AFTER launch contention, so it
    /// almost always renders. Bounded so a genuinely-broken MapLibre can't thrash the engine every switch.
    private func retryMapLibreOnReturnToMap() {
        guard useMapLibreMap, mapLibreRenderFailed, mapLibreRetriesLeft > 0 else { return }
        mapLibreRetriesLeft -= 1
        mapLibreRenderFailed = false     // republish → MapHostView re-swaps to MapLibre → fresh createMap
    }

    /// The Map tab renders on the custom globe fork: the MapLibre style emits the style-spec
    /// `projection:globe` key. Adaptive globeness — curves onto a sphere at low zoom, seamlessly flattens
    /// to the chart at chart zooms (ios/docs/GLOBE_FORK_PLAN.md).
    ///
    /// Now DEFAULT ON: the globe is the product, not an experiment. It was default-off behind the 7-tap
    /// diagnostics gate while the fork was being proven; the raster satellite/chart bases, the tile-cover
    /// fixes and the free-rotation work have since made it the better map at every zoom. Still persisted,
    /// so a pilot who turns it off keeps it off.
    @Published var useGlobeProjection = (UserDefaults.standard.object(forKey: "atc.map.globe") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(useGlobeProjection, forKey: "atc.map.globe") }
    }

    /// User chart-brightness scale (Map layers panel) — multiplies the active theme's FAA-raster
    /// brightness, so night dim / cockpit glare are tunable in the cockpit instead of hardcoded.
    /// Floored at 0.3 (a chart must never fade to invisible — same rationale as plateMinOpacity).
    @Published var chartBrightness: Double =
        min(max((UserDefaults.standard.object(forKey: "atc.map.chartBrightness") as? Double) ?? 1.0, 0.3), 1.0) {
        didSet {
            let clamped = min(max(chartBrightness, 0.3), 1.0)
            if clamped != chartBrightness { chartBrightness = clamped; return }   // didSet re-fires with the clamp
            UserDefaults.standard.set(chartBrightness, forKey: "atc.map.chartBrightness")
        }
    }

    /// Lock the chart north-up. When true the two-finger rotate gesture is DISABLED on the map and the
    /// camera is snapped back to a 0° bearing — an accidental twist in turbulence can't leave the pilot
    /// flying a rotated chart. Default ON (north-up is the chart convention); the map's compass button
    /// unlocks it for those who want to spin the globe. Persisted.
    @Published var northLocked = (UserDefaults.standard.object(forKey: "atc.map.northLock") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(northLocked, forKey: "atc.map.northLock") }
    }

    /// Live precipitation-radar overlay (RainViewer, internet). Persisted, default off; the RainViewerService
    /// fetches the latest frame while it's on + foregrounded + not thermally throttled.
    @Published var showWxRadar = UserDefaults.standard.bool(forKey: "atc.map.wxRadar") {
        didSet { UserDefaults.standard.set(showWxRadar, forKey: "atc.map.wxRadar"); syncRadar() }
    }
    /// Animated winds-aloft overlay (GFS via NOMADS, internet). Persisted, default off; `WindAloftService`
    /// fetches while it's on + foregrounded + not thermally throttled, and the particle layer only draws on
    /// the MapLibre engine.
    @Published var showWindAloft = UserDefaults.standard.bool(forKey: "atc.map.wind") {
        didSet { UserDefaults.standard.set(showWindAloft, forKey: "atc.map.wind"); syncWind() }
    }
    /// Off-field landability heatmap (`.lzpack` fact tiles, scored on device against the selected
    /// aircraft). ADVISORY ONLY — not a navigation or landing-guidance product. Default off, and it
    /// renders only on the MapLibre engine.
    ///
    /// GATING — REVERSED IN BUILD 110. This used to gate only DISCOVERY and draw for any pilot, and
    /// the emergency button armed it for everyone. A ground-truth test (the first the packs ever had)
    /// then sampled the device's own verdict at independently mapped ground: it offered 79% of solar
    /// farms and 53% of Fresno's orchards and vineyards as landing candidates, served ground directly
    /// under transmission lines 27% of the time, and ranked town edges above farmland. The
    /// shading and its ranked list are therefore DEVELOPER-ONLY until they are reworked: whether the
    /// heatmap draws is `lzRiskVisible`, never this flag alone, so a tester who had it on in 109 does
    /// not keep seeing it. The glide-energy bands below are unaffected and stay on for every pilot.
    @Published var showLZRisk = UserDefaults.standard.bool(forKey: "atc.map.lz") {
        didSet {
            UserDefaults.standard.set(showLZRisk, forKey: "atc.map.lz")
            // ⚠️ SWITCHING THE LAYER OFF MUST TAKE ITS PANEL WITH IT. The ranked list is revealed
            // from the layers panel, but a floating widget's visibility PERSISTS: reveal it once,
            // switch the shading off, and the list went on naming ground for a layer that was no
            // longer on screen — and came back on the next launch that way. The panel's own guard
            // used to read `showLZRisk || packAvailable`, an OR, so having packs on disk was enough
            // to keep it answering.
            //
            // Not symmetrical on purpose: switching the layer ON does not reveal the panel, because
            // that is a decluttering decision the pilot makes separately.
            if !showLZRisk && oldValue { widgetStore.dismiss(.landable) }
        }
    }
    /// Whether the off-field landability SHADING and its ranked list may appear at all. One place,
    /// so the map, the layers panel, the list, Downloads and the emergency button cannot disagree.
    var offFieldLayerAvailable: Bool { diagnosticsEnabled }

    /// Whether the heatmap actually draws: switched on AND available. Read this, never `showLZRisk`.
    var lzRiskVisible: Bool { showLZRisk && offFieldLayerAvailable }

    /// Live glide/arrival-energy bands from ownship state. NOT developer-gated — reach is the half of
    /// this layer the evidence supports, and the emergency button arms it for every pilot.
    @Published var showLZEnergy = UserDefaults.standard.bool(forKey: "atc.map.lzEnergy") {
        didSet { UserDefaults.standard.set(showLZEnergy, forKey: "atc.map.lzEnergy") }
    }

    /// The national "where not to go" map (`AvoidMap`). On by default: it draws only once the pilot has
    /// downloaded it, and it only ever says where NOT to put an airplane down.
    @Published var showAvoidMap = (UserDefaults.standard.object(forKey: "atc.map.avoid") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showAvoidMap, forKey: "atc.map.avoid") }
    }
    /// Include the land cover (trees, water, built-up areas) or only the hidden hazards (wires, obstacles,
    /// solar farms, orchards) and steep ground, which is always drawn. In wooded country the cover paints
    /// most of the map, and a pilot may want the hazards alone.
    @Published var showAvoidCover = (UserDefaults.standard.object(forKey: "atc.map.avoidCover") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(showAvoidCover, forKey: "atc.map.avoidCover") }
    }
    /// nil = off or not installed; otherwise changes with the file, the theme and the cover switch.
    var avoidSignature: String? {
        showAvoidMap ? AvoidTileRenderer.shared.signature(theme: theme, showCover: showAvoidCover) : nil
    }
    /// Captures the theme and cover switch the current signature was computed from; the map installs a
    /// new provider only when the signature changes, so the two always agree.
    var avoidProvider: ((String, Int, Int, Int) -> Data?)? {
        let theme = self.theme, cover = showAvoidCover, renderer = AvoidTileRenderer.shared
        return { sig, z, x, y in renderer.tilePNG(signature: sig, theme: theme, showCover: cover, z: z, x: x, y: y) }
    }
    /// Mirror of the energy layer's status line, published here so the layers panel can show it
    /// without observing the map's controller. A live layer that silently draws nothing is
    /// indistinguishable from a broken one — this is what tells them apart.
    @Published var lzEnergyStatus: String = ""
    /// The same for the HEATMAP half: which packs are mounted, or the reason none are. Without it a
    /// pilot who switches the layer on with no `.lzpack` installed sees an unchanged map and no
    /// explanation — the identical symptom to a layer that is broken.
    @Published var lzPackStatus: String = ""
    /// How many published landability cells the FILED ROUTE crosses that are not installed. Counted
    /// when a plan is filed or edited, alongside the chart prefetch, and used only to OFFER the
    /// download — never to start one. A cell is ~88 MB; the charts' silent prefetch is defensible
    /// because its packs are small, and this one would not be.
    @Published var lzRouteCoverageGap = 0

    /// True while everything the emergency button turns on is in fact on. DERIVED, never stored: the
    /// button reports the world rather than remembering what it did, so closing NRST or switching a
    /// layer off un-arms it truthfully instead of leaving a lit control over a state that is gone.
    ///
    /// The store is a PARAMETER rather than `self.widgetStore` on purpose. It is a nested
    /// ObservableObject, and a nested observable does not republish its parent — a view that reads it
    /// through `model` gets no re-render when the panel closes, so the button would stay lit over a
    /// panel that is gone (the exact staleness this derived state exists to prevent). Taking it as an
    /// argument forces the caller to hold it as an `@EnvironmentObject`, which IS the subscription.
    func emergencyArmed(compact: Bool, widgets: WidgetStore) -> Bool {
        let nrstUp = compact ? showNRSTSheet
            : (widgets.isVisible(.nrst) || widgets.leftPane == .nrst || widgets.rightPane == .nrst)
        return nrstUp && showLZEnergy && (!offFieldLayerAvailable || showLZRisk)
    }

    /// The engine-out arm: put the map up, light the off-field layers, and bring the nearest-airport
    /// panel to the front. One tap, one call, so the button and its test drive the same code.
    ///
    /// IDEMPOTENT BY DESIGN, and that is the whole safety property. It only ever turns things ON —
    /// there is no toggle here and no second-tap-undoes. The same doctrine `WidgetStore.reveal` was
    /// written for: the outcome of pressing this in an emergency must never be "it went away". Stand
    /// down is a deliberate long press (`standDownEmergency`), or the layers panel.
    func armEmergency(compact: Bool) {
        selectedTab = .map
        // The shading only where it is available at all (developer builds) — see `showLZRisk`.
        if offFieldLayerAvailable { showLZRisk = true }
        showLZEnergy = true
        if compact { showNRSTSheet = true } else { widgetStore.reveal(.nrst) }
        assert(showLZEnergy && (!offFieldLayerAvailable || showLZRisk),
               "arming must leave the glide bands on, and the shading wherever it is available")
        assert(selectedTab == .map, "arming must leave the map in front")
        assert(!compact || showNRSTSheet, "compact arming must raise the NRST sheet")
    }

    /// The deliberate undo. Separate method, separate gesture: a long press cannot be produced by the
    /// stray double-tap of a gloved hand on a bumpy deck, which is exactly the input that must not be
    /// able to switch an emergency aid off.
    func standDownEmergency(compact: Bool) {
        showLZRisk = false
        showLZEnergy = false
        if compact { showNRSTSheet = false } else { widgetStore.dismiss(.nrst) }
        assert(!showLZRisk && !showLZEnergy, "stand-down must leave both LZ layers off")
        assert(compact || (widgetStore.leftPane != .nrst && widgetStore.rightPane != .nrst),
               "stand-down left the NRST panel docked in a side pane")
    }
    /// Which altitude the wind overlay shows — an index into `WindLevel.allCases` (0 = surface,
    /// 9 = FL390), driven by the map's left-edge altitude slider. Persisted. Clamped on write so a value
    /// from a future build with more levels degrades instead of trapping; switching levels costs no
    /// network, because one download carries the whole column.
    /// Wind sprite palette. `.auto` is the shipped behaviour; the fixed hues exist because a spectrum
    /// ramp's low end sits at almost the same value as a night chart and light air vanished into it.
    @Published var windPalette: WindRamp.Palette =
        UserDefaults.standard.string(forKey: "atc.map.windPalette")
            .flatMap(WindRamp.Palette.init(rawValue:)) ?? .auto {
        didSet {
            UserDefaults.standard.set(windPalette.rawValue, forKey: "atc.map.windPalette")
        }
    }
    /// Wind sprite size multiplier (0.5…3.0). The BASE width already doubled; this is the pilot's trim on
    /// top of it, because how big a streak needs to be depends on the panel and the light.
    @Published var windSizeScale: Double = AppModel.storedWindScale("atc.map.windSize") {
        didSet {
            let c = min(max(windSizeScale, 0.5), 3.0)
            if c != windSizeScale { windSizeScale = c; return }      // re-fires, then persists
            UserDefaults.standard.set(windSizeScale, forKey: "atc.map.windSize")
            WindParticleRenderer.sizeScale = Float(windSizeScale)
        }
    }
    /// Wind sprite opacity multiplier (0.6…1.8) — the contrast trim.
    @Published var windOpacityScale: Double = AppModel.storedWindScale("atc.map.windOpacity") {
        didSet {
            let c = min(max(windOpacityScale, 0.6), 1.8)
            if c != windOpacityScale { windOpacityScale = c; return }
            UserDefaults.standard.set(windOpacityScale, forKey: "atc.map.windOpacity")
            WindRamp.opacityScale = Float(windOpacityScale)
        }
    }
    /// A missing key reads 0 from UserDefaults, which would render the sprites invisible on first launch —
    /// so absent means 1.0, not zero. Same trap the chart-brightness slider documents.
    nonisolated static func storedWindScale(_ key: String) -> Double {
        let v = UserDefaults.standard.double(forKey: key)
        return v > 0 ? v : 1.0
    }

    @Published var windLevelIndex = UserDefaults.standard.integer(forKey: "atc.map.windLevel") {
        didSet {
            let clamped = min(max(windLevelIndex, 0), WindLevel.allCases.count - 1)
            if clamped != windLevelIndex { windLevelIndex = clamped; return }   // re-fires didSet, then persists
            UserDefaults.standard.set(windLevelIndex, forKey: "atc.map.windLevel")
        }
    }
    /// NASA GIBS satellite smoke/true-colour overlay (a separate layer from the radar stub above). A
    /// translucent, prior-day satellite image over the chart — situational context, NOT current weather.
    /// Pure remote tiles (no poller), opt-in, default off; persisted. Reconciled in `ChartMapView`.
    @Published var showSmoke = UserDefaults.standard.bool(forKey: "atc.map.smoke") {
        didSet { UserDefaults.standard.set(showSmoke, forKey: "atc.map.smoke") }
    }
    /// NASA EONET natural-hazard overlay (wildfires / storms / dust / volcanoes). OFF by default —
    /// it's a network feature the pilot opts into from the layers menu. Persisted; flipping it
    /// reconciles the poller (see `eonetActive`).
    @Published var showHazards = UserDefaults.standard.bool(forKey: "atc.map.hazards") {
        didSet {
            UserDefaults.standard.set(showHazards, forKey: "atc.map.hazards")
            syncEONET()
            refreshHazardAlert()               // off → clears the banner; on → recomputes
        }
    }
    /// Live TFR layer toggle. Default ON.
    ///
    /// It used to default off, which produced a genuinely misleading map: `airspace.json` ships eight
    /// bundled features classed "TFR" (Beale AFB, Grand Forks, San Angelo …) and they draw in the SAME
    /// red at the SAME opacity and stroke width as a live one. With the airspace layer on by default
    /// and this one off, the pilot saw red TFR blocks, tapped one, and got an airspace card with no
    /// reason, no effective times and no NOTAM link — while the actual live TFRs were not drawn at all.
    @Published var showTFRs = (UserDefaults.standard.object(forKey: "atc.map.tfrs") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showTFRs, forKey: "atc.map.tfrs"); syncTFRs() }
    }
    /// Master switch for the live map background — off shows a plain background instead, saving battery on
    /// hot/old devices. Persisted (default on).
    // Default OFF (battery): with an FAA chart selected the raster replaces the Apple base outright, so
    // the base imagery adds cost without adding chart information. The layers-menu toggle re-enables it.
    @Published var mapBackgroundEnabled = (UserDefaults.standard.object(forKey: "atc.map.background") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(mapBackgroundEnabled, forKey: "atc.map.background")
            syncEONET()                    // the home map is an `eonetActive` input
            syncTFRs()
        }
    }
    /// True when the device is thermally stressed — the home map pauses so it never starves transcription.
    /// Updated (with exit hysteresis) from `ProcessInfo.thermalStateDidChangeNotification` via
    /// `applyThermal` — see there for why the exit is delayed.
    @Published var thermalSerious = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
        didSet { if didFinishInit, thermalSerious != oldValue { syncEONET(); syncTFRs(); syncRadar(); syncWind(); syncConvective(); syncRadarCells() } }   // hot → pause the pollers too
    }
    /// The single pending "clear thermalSerious" timer (M7). A device hovering at the threshold used
    /// to flip thermalSerious repeatedly, and each flip destroys + rebuilds the whole ChartMapView
    /// (new Coordinator, refetched context, reset framing). Enter is immediate (protect transcription
    /// now); exit waits out `thermalExitDwell` of sustained cooling, cancel-on-re-entry so exactly one
    /// clear is ever pending.
    private var thermalClearTask: Task<Void, Never>?
    private static let thermalExitDwell: UInt64 = 60_000_000_000   // 60 s
    /// The user's last settled map pan/zoom (M7). Set at the map's debounced settle rate, so it is
    /// deliberately NOT `@Published` (it must not re-render the console) and NOT persisted (a fresh
    /// launch frames the route). Read back only when the map rebuilds after a thermal blip.
    var lastMapCamera: SavedMapCamera?

    /// The floating-widget layout + tapped-object probe live in their OWN store (not `@Published` here) so
    /// the several-per-second live-data storm on this model never re-renders the widget chrome — see
    /// `WidgetStore`. Injected into the environment alongside this model at the app root.
    let widgetStore = WidgetStore()

    // "What's new" popup: shown once after the app updates to a newer build (gated on CFBundleVersion
    // vs the persisted `atc.lastSeenBuild`). `whatsNewEntries` holds the release notes the sheet
    // renders; Settings → About re-shows the full log without touching this gate.
    @Published var showWhatsNew = false
    @Published var whatsNewEntries: [ReleaseNote] = []
    private static let lastSeenBuildKey = "atc.lastSeenBuild"
    /// True when the sheet was opened via the `--whats-new` preview override — so dismissing it must
    /// NOT advance the persisted baseline (a preview shouldn't consume a genuine pending catch-up).
    private var whatsNewForcedPreview = false

    // Transcript ordering: false = newest at the bottom (default, auto-scrolls down); true = newest
    // at the top, so new transmissions appear without scrolling. Persisted; toggled from the
    // transcript card's sort control.
    @Published var transcriptNewestFirst = UserDefaults.standard.bool(forKey: "atc.transcriptNewestFirst") {
        didSet { UserDefaults.standard.set(transcriptNewestFirst, forKey: "atc.transcriptNewestFirst") }
    }

    /// When set, the transcript shows ONLY transmissions for this callsign — tap a callsign chip to
    /// filter to that aircraft's conversation; tap it again (or Clear) to remove the filter.
    @Published var callsignFilter: String?

    /// Toggle the conversation filter for a callsign (set it, or clear it if already active).
    func toggleCallsignFilter(_ cs: String) {
        callsignFilter = (callsignFilter == cs) ? nil : cs
    }

    // Sidebar widget customization: which cards are shown, in what order. Edited in-place via a
    // long-press (add / remove / drag-reorder) so the layout can be trimmed for iPad Split View /
    // Slide Over. Persisted so the choice survives relaunch.
    @Published var widgets: [SidebarWidget] = AppModel.loadWidgets() { didSet { Self.saveWidgets(widgets) } }
    @Published var editingWidgets = false

    // Performance / debug readouts (per-transmission RTF + latency). Off by default — most users
    // don't want the numbers; toggle on in Settings. Persisted.
    @Published var showDebug = UserDefaults.standard.bool(forKey: "atc.showDebug") {
        didSet {
            UserDefaults.standard.set(showDebug, forKey: "atc.showDebug")
            // Turning on "Show performance data" surfaces the debug widgets (CPU/thermal + latency)
            // so they're discoverable without the long-press Add-widget menu. Only on a genuine
            // user toggle (`didFinishInit`) — not the `--debug` launch flag, which shouldn't mutate
            // the saved sidebar layout.
            if showDebug, didFinishInit {
                for w in [SidebarWidget.diagnostics, .latency] where !widgets.contains(w) { widgets.append(w) }
            }
        }
    }
    private var didFinishInit = false

    // Squelch: Auto (default) learns the channel noise floor from the gaps between transmissions
    // so the transcriber only wakes on real speech (saves battery on a quiet feed); Manual uses a
    // fixed threshold. Persisted; hot-applied to the running VAD.
    @Published var squelchAuto = (UserDefaults.standard.object(forKey: "atc.squelchAuto") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(squelchAuto, forKey: "atc.squelchAuto"); applySquelch() }
    }
    @Published var manualSquelch = (UserDefaults.standard.object(forKey: "atc.manualSquelch") as? Double) ?? 0.2 {
        didSet {
            UserDefaults.standard.set(manualSquelch, forKey: "atc.manualSquelch")
            if !suppressCalibrationClear { calibratedGateRMS = nil }   // dragging the slider overrides a calibration
            applySquelch()
        }
    }
    /// An absolute manual gate (RMS) from mic calibration — used verbatim (uncapped) when Manual is on,
    /// so a loud room gets its true gate instead of one clamped to the slider ceiling. nil = use the
    /// slider. Cleared when the user drags the slider. Persisted.
    @Published var calibratedGateRMS: Float? = (UserDefaults.standard.object(forKey: "atc.calibratedGate") as? Double).map(Float.init) {
        didSet {
            if let g = calibratedGateRMS { UserDefaults.standard.set(Double(g), forKey: "atc.calibratedGate") }
            else { UserDefaults.standard.removeObject(forKey: "atc.calibratedGate") }
        }
    }
    /// Guards the manualSquelch didSet from wiping a just-applied calibration when WE move the slider.
    private var suppressCalibrationClear = false

    // Speaker diarization: split merged transmissions and put each speaker on its own line. On by
    // default; persisted; hot-applied to the running pipeline.
    @Published var diarizationEnabled = (UserDefaults.standard.object(forKey: "atc.diarization") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(diarizationEnabled, forKey: "atc.diarization")
            session?.setDiarization(diarizationEnabled)
        }
    }

    // Dead-air filter: drop radio noise BEFORE the transcriber sees it. On by default — on 500 held-out
    // no-speech clips the model invented words on 66% of them (including fully-formed clearances), and
    // the energy squelch can't catch it because radio noise is loud. Measured on the real corpora the
    // filter drops 0 of 139 real transmissions and rejects 464 of 500 dead-air clips. Persisted;
    // hot-applied. Off restores the previous behaviour exactly.
    @Published var deadAirFilterEnabled = (UserDefaults.standard.object(forKey: "atc.filter.deadAir") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(deadAirFilterEnabled, forKey: "atc.filter.deadAir")
            session?.setDeadAirFilter(deadAirFilterEnabled)
        }
    }

    // EXPERIMENTAL acoustic fill: when a line's speaker can't be told from the words, guess it from the
    // sound of the voice. OFF by default — on a single radio frequency every voice shares the same
    // channel, so voice-based guessing is unreliable (a corpus study measured ~coin-flip accuracy).
    // Persisted; hot-applied to the running session's labeler. Only has any effect when "Separate
    // speakers" is also on (it needs the per-line voice clusters).
    @Published var acousticFillEnabled = (UserDefaults.standard.object(forKey: "atc.acousticFill") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(acousticFillEnabled, forKey: "atc.acousticFill")
            session?.setAcousticFill(acousticFillEnabled)
        }
    }

    // Live-feed monitor: play the internet feed out the speakers so it can be heard/verified (mic &
    // USB are NOT monitored — feedback). Persisted; toggled by the speaker button. Muting just sets
    // the player volume so it doesn't disrupt the running stream.
    @Published var monitorEnabled = (UserDefaults.standard.object(forKey: "atc.monitorEnabled") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(monitorEnabled, forKey: "atc.monitorEnabled"); audioMonitor.setMuted(!monitorEnabled) }
    }
    private let audioMonitor = AudioMonitor()

    // Online ADS-B traffic: fetch in-range aircraft (callsigns + N-numbers) from a public feed so the
    // corrector can lock a misheard callsign onto a plane actually on frequency. OFF by default
    // (network + battery opt-in); persisted. Polls only while ON, a live session is running, and the
    // app is foregrounded. `aircraft` drives the UI; the corrector block is injected separately with
    // a read-site expiry so stale data can never be used (see `injectTraffic`).
    @Published var adsbStreamingEnabled = (UserDefaults.standard.object(forKey: "atc.adsbStreaming") as? Bool) ?? false {
        didSet {
            UserDefaults.standard.set(adsbStreamingEnabled, forKey: "atc.adsbStreaming")
            if !adsbStreamingEnabled { clearTraffic() }
            syncADSB()
        }
    }
    /// The small number beside each aircraft: how many hundreds of feet above (+) or below (-) you it is.
    /// OFF by default: it adds text to a busy map, so the pilot asks for it.
    @Published var trafficAltitudeTagsEnabled = (UserDefaults.standard.object(forKey: "atc.trafficAltitudeTags") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(trafficAltitudeTagsEnabled, forKey: "atc.trafficAltitudeTags") }
    }
    /// Your altitude as traffic is compared with it, from the receiver the map is drawing you with.
    /// Live fixes only: a last known altitude is no measure of where traffic is now.
    var ownAltitudes: OwnAltitudes {
        if let s = freshStratuxGPS { return OwnAltitudes(ellipsoidFt: s.altEllipsoidFt) }
        return liveDeviceFix.map(OwnAltitudes.init(device:)) ?? OwnAltitudes()
    }
    /// What the maps draw, by `Aircraft.hex`. Empty while the setting is off.
    var trafficAltitudeTags: [String: String] {
        trafficAltitudeTagsEnabled ? TrafficAltitude.tags(for: aircraft, own: ownAltitudes, now: trafficClock) : [:]
    }
    /// The seeded sky of `--demo-traffic` is never heard again, so it is always measured at the moment it was seeded.
    var trafficClock: Date { demoTrafficMode ? (aircraft.first?.fetchedAt ?? Date()) : Date() }

    /// No aircraft stays on the map longer than this after it was last heard, whatever its feed is doing.
    static let maxTrafficAgeSec: TimeInterval = 60

    /// Traffic grows old in silence. A Stratux that drops with online traffic off has no publisher left to clear its
    /// last aircraft, and an online feed that is failing prunes only when it polls. So every few seconds the aircraft
    /// that are gone come off the map, and the map is drawn again when a number has just become too old to show.
    func ageTraffic(now: Date = Date()) {
        guard !demoTrafficMode, !aircraft.isEmpty else { return }
        let heard = aircraft.filter { !$0.isStale(window: Self.maxTrafficAgeSec, now: now) }
        if heard.count != aircraft.count {
            showTraffic(heard, updatedAt: heard.isEmpty ? nil : aircraftUpdatedAt)
        } else if trafficAltitudeTagsEnabled, aircraft.contains(where: {
            let age = now.timeIntervalSince($0.altitudeTime)
            return age > TrafficAltitude.maxAgeSec && age <= TrafficAltitude.maxAgeSec + 10      // two ticks of the timer
        }) {
            objectWillChange.send()
        }
    }
    func showTraffic(_ list: [Aircraft], updatedAt: Date?) {
        aircraft = list
        aircraftUpdatedAt = updatedAt
        inRangeCallsignKeys = Set(list.flatMap { ac in
            [ac.callsign, ac.registration].compactMap { $0?.uppercased() }
        })
    }
    @Published private(set) var aircraft: [Aircraft] = []
    @Published private(set) var aircraftUpdatedAt: Date?
    @Published private(set) var adsbStatus: ADSBStatus = .idle
    /// Uppercased callsign/registration keys of the current fresh in-range contacts. A transcript
    /// row's ✈ chip derives "in range" from this at render time, so the live badge tracks the feed
    /// instead of freezing whatever was true when the line was decoded.
    @Published private(set) var inRangeCallsignKeys: Set<String> = []
    /// Absolute trust window (seconds) stamped on the injected traffic block; the corrector consumes
    /// it only while `Date() < snapshotAt + this`. Keep ≈2.4× the service poll interval.
    private let adsbTrustWindow: TimeInterval = 12
    private var trafficEpoch = 0
    private var scenePhaseActive = true
    /// Backgrounding (home screen / app switcher) pauses capture so the app doesn't keep streaming +
    /// playing the live feed in the background. These remember what to resume when the app returns.
    private var backgroundPaused = false
    private var backgroundResumeSource: SourceKind?
    /// Constructed in `init` (IUO so the publish closures can capture a fully-initialized `self`).
    private var adsbService: ADSBService!

    // NASA EONET natural hazards (map overlay; route/vicinity alerts ride the same snapshot).
    // Polls only while hazard awareness is wanted (see `eonetActive`); the last snapshot is
    // disk-cached by the service so the layer shows immediately (with an age note) on relaunch.
    @Published private(set) var hazardEvents: [EONETEvent] = []
    @Published private(set) var hazardsUpdatedAt: Date?
    @Published private(set) var eonetStatus: EONETStatus = .idle
    /// The route/vicinity hazard banner (nil = nothing to show). Recomputed off-main by
    /// `refreshHazardAlert` on hazard snapshots, plan changes, and ≥5 NM ownship movement.
    @Published private(set) var hazardAlert: HazardAlert?
    /// Events the pilot dismissed from the banner. Transient; cleared when the plan changes.
    private var hazardDismissedIDs: Set<String> = []
    private var hazardAlertEpoch = 0
    /// `--demo-hazards` screenshot mode: seed synthetic events and SUPPRESS the live poller so the
    /// seeded snapshot isn't clobbered by a live fetch (the demo has to work offline and on-screen).
    private var demoHazardsMode = false
    /// `--demo-storms`: hold the seeded cells and keep both live pollers off them.
    private var demoStormMode = false
    /// `--demo-traffic`: seeded ADS-B contacts, with both live feeds held off (see `applyTraffic`
    /// and `adsbActive`) so a real poll cannot land on top of them mid-screenshot.
    private var demoTrafficMode = false
    /// Ownship position of the last alert recompute — the movement dedup anchor.
    private var lastHazardAlertCenter: Coord?
    private static let hazardRecomputeNm: Double = 5
    /// Built in `init` alongside `adsbService`.
    private var eonetService: EONETService!

    // Live TFR layer (FAA tfr.faa.gov) — the dynamic counterpart to the bundled Special Use Airspace.
    @Published private(set) var tfrs: [TFR] = []
    @Published private(set) var tfrsUpdatedAt: Date?
    @Published private(set) var tfrStatus: TFRStatus = .idle
    private var tfrService: TFRService!

    // Convective SIGMET storm-penetration alert (AWC) — the only in-flight product that states a
    // thunderstorm's shape, its tops AND its motion, which is what an avoidance call needs. See
    // `ConvectiveSigmetService` for why this is not built on the precipitation radar the map draws.
    @Published private(set) var convectiveCells: [ConvectiveCell] = []
    @Published private(set) var convectiveUpdatedAt: Date?
    @Published private(set) var convectiveStatus: ConvectiveStatus = .idle
    /// The storm-penetration banner's contents, worst first (empty = nothing to show). Recomputed off
    /// main by `refreshConvectiveAlert` on each snapshot and every 2 NM of ownship movement.
    @Published private(set) var convectiveThreats: [ConvectiveThreat] = []

    /// Every storm cell the map should outline: the MERGED list, from the same pass that produced
    /// `convectiveThreats`, so the shape under the banner is the shape the banner reasoned about.
    ///
    /// ⚠️ THIS IS THE MERGED LIST, NOT THE DISMISS-FILTERED ONE, AND THAT IS THE POINT. The X on the
    /// banner means *stop shouting at me* — it does not mean the thunderstorm went away. A pilot
    /// dismisses the text precisely when they have read it and are now flying around the thing, which
    /// is the moment the outline is worth the most. So a dismissal takes a cell out of
    /// `convectiveThreats`, which drops the banner and the bold weight with it, and leaves the cell
    /// drawn in the quieter known-cell style. Filtering here instead would make tapping X erase the
    /// weather from the map.
    @Published private(set) var convectiveDrawCells: [ConvectiveCell] = []
    /// The instant `convectiveDrawCells` was computed — the fixed time their rings are advanced to.
    /// See the warning on `ConvectiveCellDraw` for why the map must not advance them to `Date()`.
    @Published private(set) var convectiveDrawAt: Date = .distantPast
    /// Bulletins left out of the last pass because there were more than the alert can hold.
    @Published private(set) var convectiveCut = 0

    /// ⚠️ THE ONE LAYER IN THIS APP THAT DEFAULTS **ON**.
    ///
    /// Every other overlay defaults off, because the pilot should choose what clutters the map and a
    /// poller nobody asked for is wasted bandwidth. This one is different in kind: it is the warning for
    /// flying into a thunderstorm, and a warning a pilot has to find in a menu before it can save them
    /// is not much of a warning. `UserDefaults.bool(forKey:)` returns false for an unset key, so the
    /// default is read through `object(forKey:)` — that distinction is the whole mechanism here.
    @Published var convectiveAlertsEnabled =
        UserDefaults.standard.object(forKey: "atc.alert.convective") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(convectiveAlertsEnabled, forKey: "atc.alert.convective")
            guard didFinishInit, convectiveAlertsEnabled != oldValue else { return }
            syncConvective()
            refreshConvectiveAlert()           // off → clears the banner; on → recomputes
        }
    }
    /// Warnings the pilot dismissed, keyed by `ConvectiveCell.dismissKey` — id AND issue time, so a
    /// reissued series number alerts again. See the warning on that property. The value is the worst
    /// warning dismissed for it: see `ConvectiveAlert.isSilenced`.
    private var convectiveDismissed: [String: ConvectiveThreat.Kind] = [:]
    /// Which storms the pilot has already been signalled about.
    private var stormAnnouncer = StormAnnouncer()
    /// The sound, haptic and VoiceOver line for a new storm warning. A test listens here instead.
    var stormSignal: @MainActor (String) -> Void = { StormSignal.play($0) }
    private var convectiveEpoch = 0
    /// Ownship position at the last recompute — the movement dedup anchor.
    private var lastConvectiveCenter: Coord?
    /// Tighter than the 5 NM hazard-corridor edge: this alert reports minutes-to-encounter, so it is
    /// recomputed roughly every 24 s at jet speeds rather than every minute.
    private static let convectiveRecomputeNm: Double = 2
    private var convectiveService: ConvectiveSigmetService!
    /// Where the saved TFRs and storm reports are kept. nil = Application Support; a test sets a folder of its
    /// own, or what the app last downloaded would replace what the test hands over.
    nonisolated(unsafe) static var hazardCacheDirectory: URL?

    // MRMS radar-derived storm cells — the source that finds a thunderstorm nobody issued a bulletin
    // about, and the only one that supplies a MEASURED top. See `MRMSEchoTopService` for why it is a
    // separate poller: it is position-dependent and its motion has to be cross-correlated, not read.
    @Published private(set) var radarCells: [ConvectiveCell] = []
    @Published private(set) var radarCellsUpdatedAt: Date?
    @Published private(set) var radarCellStatus: MRMSEchoTopService.Status = .idle

    /// The second alert layer that defaults ON, and for the same reason as `convectiveAlertsEnabled`:
    /// it is the half of the storm warning that covers the cell no bulletin mentions, which is the case
    /// the pilot is least able to catch for themselves. It carries a real cost the others do not — about
    /// 364 KB per refresh, ~4.4 MB/hour — so it gets its own switch and the menu states the number.
    @Published var radarStormCellsEnabled =
        UserDefaults.standard.object(forKey: "atc.alert.radarcells") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(radarStormCellsEnabled, forKey: "atc.alert.radarcells")
            guard didFinishInit, radarStormCellsEnabled != oldValue else { return }
            syncRadarCells()
            if !radarStormCellsEnabled { radarCells = []; radarCellsUpdatedAt = nil }
            refreshConvectiveAlert()
        }
    }
    private var radarCellService: MRMSEchoTopService!

    // Rain in the next hour, read off MRMS reflectivity and extrapolated along the measured echo motion.
    // Ownship is polled; any tapped point is answered on demand through `rainNowcast(at:)`. See
    // `RainNowcastService` for the data cost (~1 MB per refresh, 15 to 30 MB/hour) and `RainNowcast` for the
    // method. Defaults ON: it is passive (a card row and an advisory banner), US-only, and has its own switch.
    @Published var rainNowcastEnabled =
        UserDefaults.standard.object(forKey: "atc.wx.rainnowcast") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(rainNowcastEnabled, forKey: "atc.wx.rainnowcast")
            guard didFinishInit, rainNowcastEnabled != oldValue else { return }
            if !rainNowcastEnabled { ownshipRainNowcast = nil }
            syncRainNowcast()
        }
    }
    @Published private(set) var ownshipRainNowcast: RainNowcast.Result?
    /// The start minute the pilot dismissed the banner for. Re-arms once the forecast stops calling for a
    /// start (rain arrived, or the threat went away), so the NEXT shower still gets a banner.
    @Published private var rainBannerDismissed = false
    private var rainNowcastService: RainNowcastService!
    private var lastRainNowcastCenter: Coord?
    private static let rainNowcastRecentreNm: Double = 5
    /// Banner lead time: rain forecast to start within this many minutes, and not already raining.
    static let rainBannerLeadMin = 15
    /// The forecast is for a fixed point, so above this ground speed its times mean nothing to the
    /// aircraft: the ownship poll stops and the banner goes away.
    nonisolated static let rainBannerMaxGroundSpeedKt = 40.0
    /// Whether the ownship poll was last told to run.
    private var rainNowcastPolling = false

    /// Ownship position last handed to the MRMS poller. Coarser than the alert's own recompute edge —
    /// the service only needs to know when the aircraft is leaving the window it decoded.
    private(set) var lastRadarCellCenter: Coord?
    private static let radarCellRecentreNm: Double = 15

    // Stratux receiver: an on-board ADS-B/GPS box (+ a cockpit-audio sidecar on its Pi) reached over
    // its own Wi-Fi. The traffic/GPS link runs whenever `stratuxEnabled` is on and the app is
    // foregrounded — no Start needed (see `stratuxTrafficActive`); cockpit AUDIO additionally requires
    // picking "Stratux receiver" as the input source and starting a run. Host + audio port persisted;
    // the traffic block feeds the SAME corrector pipeline as adsb.lol (see `applyTraffic`).
    /// The always-on Stratux link switch: traffic + GPS stream whenever this is on and the app is
    /// foregrounded (standby off) — independent of the input source (that only gates audio). Toggled
    /// from the Stratux bar (console) or Settings; auto-enabled by picking the receiver as the input.
    /// The initial value is assigned in `init` (migration: users who had the receiver selected as
    /// their source before this switch existed keep working).
    @Published var stratuxEnabled = false {
        didSet {
            guard didFinishInit, stratuxEnabled != oldValue else { return }
            UserDefaults.standard.set(stratuxEnabled, forKey: "atc.stratuxEnabled")
            // Surface the link card in the sidebar when the link turns on (mirrors the source
            // picker's auto-add) so the connection state is visible without the Add-widget menu.
            if stratuxEnabled, !widgets.contains(.stratux) { widgets.append(.stratux) }
            // Flipping the link changes BOTH providers — an enabled link also suppresses the
            // internet ADS-B poller (see `adsbActive`) — so reconcile both, not just Stratux.
            syncTraffic()
        }
    }
    @Published var stratuxHost = UserDefaults.standard.string(forKey: "atc.stratuxHost") ?? "192.168.10.1" {
        didSet {
            UserDefaults.standard.set(stratuxHost, forKey: "atc.stratuxHost")
            if didFinishInit, stratuxHost != oldValue { syncStratux() }
        }
    }
    // MARK: Obelisk cockpit-audio appliance
    //
    // Audio-only sibling of the Stratux, running the identical sidecar on its own access point.
    // Kept as separate settings rather than reusing the Stratux fields because a cockpit can
    // legitimately carry both — a Stratux for traffic/GPS and an Obelisk for audio — and sharing
    // one address field would make selecting one silently break the other.
    @Published var obeliskHost = UserDefaults.standard.string(forKey: "atc.obeliskHost")
        ?? CockpitDeviceKind.obelisk.defaultHost {
        didSet { UserDefaults.standard.set(obeliskHost, forKey: "atc.obeliskHost") }
    }
    @Published var obeliskAudioPort = (UserDefaults.standard.object(forKey: "atc.obeliskAudioPort") as? Int)
        ?? CockpitDeviceKind.obelisk.defaultAudioPort {
        didSet { UserDefaults.standard.set(obeliskAudioPort, forKey: "atc.obeliskAudioPort") }
    }
    /// Last observed battery state, refreshed from the Obelisk's `/health`. Nil until probed, and
    /// always nil for a Stratux (no battery).
    @Published var obeliskBattery: BatteryTelemetry?
    /// Result of the most recent discovery sweep, newest first — drives the Settings device list.
    @Published var cockpitDevices: [CockpitDeviceStatus] = []

    /// Probe both appliance addresses and publish the result. Safe to call repeatedly; bounded by
    /// `CockpitDeviceProbe.timeout` per device, so worst case is a couple of seconds.
    func refreshCockpitDevices() async {
        let overrides: [CockpitDeviceKind: (host: String, port: Int)] = [
            .stratux: (stratuxHost, stratuxAudioPort),
            .obelisk: (obeliskHost, obeliskAudioPort),
        ]
        let found = await CockpitDeviceProbe.discover(overrides: overrides)
        await MainActor.run {
            self.cockpitDevices = found
            self.obeliskBattery = found.first(where: { $0.kind == .obelisk })?.health?.battery
        }
    }

    @Published var stratuxAudioPort = (UserDefaults.standard.object(forKey: "atc.stratuxAudioPort") as? Int) ?? 8090 {
        didSet { UserDefaults.standard.set(stratuxAudioPort, forKey: "atc.stratuxAudioPort") }
    }
    @Published private(set) var stratuxGPS: StratuxGPS? {
        didSet {
            // Ownship moved → re-resolve the GPS-vicinity corrector grounding (in-cockpit feeds only;
            // `syncGrounding` dedups by distance so a ~1 Hz fix doesn't rescan the nav table every tick).
            guard didFinishInit, stratuxGPS?.coordinate != oldValue?.coordinate else { return }
            syncGrounding()
            maybeRefreshHazardAlertForMovement()   // vicinity hazard check rides the same movement edge
            maybeRefreshConvectiveForMovement()    // and so does the storm-penetration projection
            maybeRecentreRadarCells()             // and the radar window follows the aircraft
            rearmConstraintWarningIfPassed()
        }
    }
    /// When the last Stratux fix was RECEIVED (device clock). The wire struct carries no timestamp, and
    /// the service withdraws a lost fix only after a poll has failed, which can take a full request
    /// timeout, so without this a dropped Wi-Fi link freezes the ownship at a stale
    /// position that keeps drawing as live. Stamped only on a fresh, fixed sample.
    private var stratuxGPSAt: Date?

    /// A Stratux ownship fix older than this is treated as lost. The receiver reports at ~1 Hz, so a gap
    /// this long means the link, not just a single dropped packet — err toward falling back to the
    /// device GPS rather than trusting a frozen triangle.
    static let stratuxOwnshipMaxAge: TimeInterval = StratuxService.gpsMaxAge

    /// The Stratux ownship position ONLY when it is both FIXED and FRESH; nil otherwise so callers fall
    /// through to the integrity-gated device fix instead of a stale or no-fix Stratux coordinate. This
    /// is the single gate every ownship-plotting path must go through — keying on `coordinate != nil`
    /// alone (the old bug) drew a lost-lock or minutes-old receiver as authoritative ownship.
    var trustedStratuxOwnship: Coord? {
        guard let s = stratuxGPS, s.hasFix, let at = stratuxGPSAt,
              gpsClock().timeIntervalSince(at) <= Self.stratuxOwnshipMaxAge else { return nil }
        return s.coordinate
    }

    /// True when a Stratux fix is currently trustworthy — used to decide whether the device-GPS
    /// integrity verdict (which describes a DIFFERENT receiver) applies to the drawn ownship.
    var stratuxOwnshipTrusted: Bool { trustedStratuxOwnship != nil }

    /// The Stratux sample to feed the GPS READOUTS (bottom bar, widget, ETE, breadcrumb) — the full
    /// struct only when it is fixed AND fresh, nil otherwise so the readout merge falls through to the
    /// device fix. The DRAWN ownship already gates on `trustedStratuxOwnship`; the numeric readouts must
    /// use the SAME freshness or the bar keeps showing a frozen "STRATUX / Good / 120 kt" minutes after
    /// the link dropped while the map has already fallen back — the map and the numbers disagreeing.
    var freshStratuxGPS: StratuxGPS? {
        guard let s = stratuxGPS, s.hasFix, let at = stratuxGPSAt,
              gpsClock().timeIntervalSince(at) <= Self.stratuxOwnshipMaxAge else { return nil }
        return s
    }

    /// Ingest a Stratux GPS sample on the main actor, stamping the receive time on a usable fix so
    /// freshness can be judged. A nil or no-fix sample clears the stamp so the coordinate ages out.
    /// Internal so a test can be the receiver.
    func ingestStratuxGPS(_ gps: StratuxGPS?) {
        if let gps, gps.hasFix {
            let now = gpsClock()
            stratuxGPSAt = now
            lastStratuxFix = (gps, now)
        } else {
            stratuxGPSAt = nil
        }
        stratuxGPS = gps
        refreshGPSStatus()
    }

    /// The last usable Stratux sample, kept when the link drops. An iPad with no GPS of its own has nothing else
    /// to show, and where the aircraft was is worth more than an empty map.
    private var lastStratuxFix: (gps: StratuxGPS, at: Date)?

    @Published private(set) var stratuxStatus: StratuxStatus = .idle {
        didSet {
            // The internet poller stands down only while the Stratux is CONNECTED, so its connection
            // state is an EDGE that has to reconcile the other feed — otherwise a receiver that drops
            // mid-flight leaves the pilot with no traffic at all until they toggle something, which is
            // the same "a restored toggle is not an edge" trap that left radar dead for a whole session.
            guard didFinishInit, stratuxStatus != oldValue else { return }
            let wasSupplying = (oldValue == .connected), nowSupplying = (stratuxStatus == .connected)
            if wasSupplying != nowSupplying { syncADSB() }
        }
    }
    /// Built in `init` alongside `adsbService`.
    private var stratuxService: StratuxService!

    // Standby: a one-tap low-power state that stops capture (and releases the audio session) and
    // dims to a dark screen, so leaving the app monitoring a quiet feed doesn't drain the battery.
    @Published var standby = false
    private var resumeSource: SourceKind?
    /// The source that will restart on Resume (nil if nothing was running when standby began).
    var resumeSourceLabel: String? { resumeSource?.rawValue }

    // First-launch model download gate: true when no Whisper model is bundled or downloaded yet.
    // Drives the full-screen `OnboardingDownloadView`. `modelSource` is a small status badge.
    @Published var needsOnboarding = false
    @Published var modelSource = "—"

    private var engine: TranscriberEngine?
    private var session: TranscriptionSession?
    // Bumped on every model switch. A slow/stuck load checks it at its commit point and discards its
    // result if a newer switch superseded it, so an abandoned load can't clobber the live selection.
    private var modelSwapGeneration = 0
    // The in-flight load + its watchdog, cancelled when a newer switch starts. Cancellation can't
    // interrupt a non-cancellable CoreML compile mid-flight, but it stops the superseded load from
    // doing any more work once that step returns — so heavy compiles don't pile up across rapid taps.
    private var loadTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    // The slow-tier llama.cpp engine, cached so a whisper-model swap doesn't reload the ~400 MB GGUF
    // (the fixer is independent of which speech model is active). Dropped when the backend leaves .local.
    private var cachedLLMEngine: LLMEngine?
    private var cachedLLMBackend: LLMBackend = .off
    private var llmBuildTask: Task<LLMEngine?, Never>?   // single owner: a concurrent build awaits it, never double-loads
    private var clips: [DiagnosticClip] = []
    private var liveContext: ATCContext?
    private var feedKey: String?
    private var liveMode = false
    private var llmDeferred = false   // the ~400 MB LLM load was kept off the launch path → build on first Start
    /// The speech-model load stashed off the launch path (heat) — consumed by the first Start.
    private var pendingModelLoad: (models: [String: String], active: String, audioDir: String?)?
    /// Did the user press Start to trigger the in-flight model load? Carried through every load fallback
    /// (a too-slow model → Small) so the pilot's "begin capturing" intent isn't dropped on the way (M13).
    private var loadStartIntent = false
    /// A first-load watchdog that fired while BACKGROUNDED (where a slow compile is expected, not stuck)
    /// records itself here instead of wiping a fine model; foreground re-arms it so a genuinely hung
    /// compile is still eventually surfaced rather than stranding the app on the loading spinner.
    private var pendingLoadWatchdog: (active: String, gen: Int)?

    // GPS-vicinity corrector grounding (in-cockpit feeds). Resolves the surrounding airports off-main
    // and pushes them to the running session as ownship moves — the analogue of the traffic push.
    private let groundingStore = AirportContextStore()
    /// The source of the RUNNING session (nil when stopped). Grounding follows what's actually
    /// transcribing, NOT the picker — the picker can change mid-run without swapping the live source.
    private var groundingSource: SourceKind?
    /// Ownship position of the last resolve — the movement dedup anchor (nil re-arms a fresh resolve).
    private var lastGroundingCenter: Coord?
    /// Bumped on every resolve/clear so a stale off-main resolution that lands late is dropped.
    private var groundingEpoch = 0
    private static let vicinityRadiusNm: Double = 40       // SOFT LLM/Whisper union — the surrounding vicinity
    private static let hardGroundingRadiusNm: Double = 15  // HARD SlotSnap — only the nearest airport, terminal-area
    private static let vicinityAirportCap = 6              // airports fed into the soft union
    private static let groundingRecomputeNm: Double = 2    // ownship movement before a re-scan
    private var storedCPUOnly = false
    private var modelDirs: [String: String] = [:]   // whisper variant id → on-disk model folder
    private var audioDirPath: String?               // demo clips dir, kept for model re-load on switch

    init(flightRecorder recorder: FlightRecorder? = nil, logbook book: Logbook? = nil) {
        // Built HERE rather than as a default argument: a default argument expression is evaluated
        // in a nonisolated context and `FlightRecorder` is `@MainActor`, so it will not compile.
        // The internal name differs from the label so it cannot shadow `self.flightRecorder` later
        // in this initialiser, which refers to the property by bare name.
        self.flightRecorder = recorder ?? FlightRecorder()
        self.logbook = book ?? Logbook()
        // SANITIZER: the Clearance Test Bench's sandbox ownship (N8925T / "Piper Seneca") must never
        // masquerade as the pilot's real aircraft. The crash-leak case is already handled up front by
        // `recoverIfInterrupted()` (breadcrumb restore); this is only a belt-and-suspenders for stale
        // residue. CRITICAL: N8925T is also a real registered tail — a pilot may legitimately type it
        // into their plan without saving a profile. So only strip when the bench was ever UNLOCKED
        // (`diagnosticsEnabled`): a user who never opened diagnostics keeps their real aircraft (M16).
        if diagnosticsEnabled, var fp = flightPlan,
           fp.callsign.caseInsensitiveCompare(ClearanceScenarioCatalog.ownship.callsign) == .orderedSame,
           !aircraftProfiles.contains(where: { $0.callsign.caseInsensitiveCompare(fp.callsign) == .orderedSame }) {
            fp.callsign = ""; fp.aircraftType = ""
            flightPlan = fp.isEmpty ? nil : fp
            NSLog("Obelisk: stripped test-bench sandbox aircraft from the persisted flight plan.")
        }
        // Build the ADS-B service first. Its callbacks hop to the main actor: `onUpdate` applies the
        // pruned contacts + re-injects the corrector block with a fresh expiry; `onStatus` surfaces
        // feed health. `[weak self]` is safe — every stored property has a default, so `self` is fully
        // initialized here.
        adsbService = ADSBService(
            onUpdate: { [weak self] list, snapshotAt in
                Task { @MainActor in self?.applyTraffic(list, snapshotAt: snapshotAt, from: .internet) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in
                    self?.adsbStatus = status
                    // .idle is published ONLY by the service's stop() (i.e. the poller is now
                    // stopped/disabled), so any LATER run begins with a fresh first poll — reset the
                    // flag here, or the restarted poller's first healthy fetch briefly read as
                    // "feed idle — toggle to retry" after every stop/start cycle.
                    self?.adsbHasPolledOnce = (status != .idle)
                }
            })
        // Stratux receiver: traffic feeds the SAME `applyTraffic` pipeline as adsb.lol; GPS +
        // link health drive UI status only. Active whenever the Stratux link is enabled + the app is
        // foregrounded — independent of the input source (see `stratuxTrafficActive`).
        stratuxService = StratuxService(
            onTraffic: { [weak self] list, snapshotAt in
                Task { @MainActor in self?.applyTraffic(list, snapshotAt: snapshotAt, from: .stratux) }
            },
            onGPS: { [weak self] gps in
                Task { @MainActor in self?.ingestStratuxGPS(gps) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.stratuxStatus = status }
            })
        // NASA EONET natural hazards: same publish-hops-to-main shape as the other services.
        // Polling is gated by `eonetActive` (layer on + a map to show it, foregrounded, not hot).
        eonetService = EONETService(
            onUpdate: { [weak self] events, snapshotAt in
                Task { @MainActor in self?.applyHazards(events, snapshotAt: snapshotAt) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.eonetStatus = status }
            })
        // Live FAA TFR layer: same publish-hops-to-main shape.
        tfrService = TFRService(
            config: .init(cacheDirectory: Self.hazardCacheDirectory),
            onUpdate: { [weak self] tfrs, at in
                Task { @MainActor in self?.tfrs = tfrs; self?.tfrsUpdatedAt = at }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.tfrStatus = status }
            })

        convectiveService = ConvectiveSigmetService(
            config: .init(cacheDirectory: Self.hazardCacheDirectory),
            onUpdate: { [weak self] cells, at in
                Task { @MainActor in self?.applyConvective(cells, snapshotAt: at) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.convectiveStatus = status }
            })

        radarCellService = MRMSEchoTopService(
            onUpdate: { [weak self] cells, at in
                Task { @MainActor in self?.applyRadarCells(cells, frameAt: at) }
            },
            onStatus: { [weak self] status in
                Task { @MainActor in self?.radarCellStatus = status }
            })

        rainNowcastService = RainNowcastService(onOwnship: { [weak self] result in
            Task { @MainActor in self?.applyOwnshipRainNowcast(result) }
        })

        if diagnosticRecovered {
            NSLog("Obelisk: restored the real flight plan after an interrupted test bench.")
        }

        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if let t = value("--theme").flatMap(AppTheme.init(rawValue:)) { theme = t }
        switch value("--source") {
        case "live", "feed": source = .liveFeed
        case "mic": source = .microphone
        case "usb": source = .usbAudio
        case "replay": source = .replay
        default: break
        }
        // The Stratux link switch, evaluated AFTER `source` is settled. Migration: the switch didn't
        // exist before build 29 — "enabled" was implied by having the receiver selected as the source —
        // so a user in that state keeps traffic/GPS streaming without touching anything. (didSet side
        // effects are inert here: `didFinishInit` is still false.)
        stratuxEnabled = (UserDefaults.standard.object(forKey: "atc.stratuxEnabled") as? Bool)
            ?? (source == .stratux)
        if let link = value("--link") { streamURL = link }
        if args.contains("--debug") { showDebug = true }   // surface perf metrics (verification)
        if args.contains("--correct") { correctionEnabled = true }
        if args.contains("--llm") { correctionEnabled = true; llmBackend = .local }
        if args.contains("--llm-foundation") { correctionEnabled = true; llmBackend = .foundation }
        // Demo / screenshot affordance: seed a sample cross-country plan so the route map has a route
        // to draw without filing one (every ident resolves in the bundled nav DB). Persists like a
        // filed plan; harmless otherwise.
        if args.contains("--demo-flightplan") {
            flightPlan = FlightPlan(departure: "KBOS", destination: "KORD",
                                    route: ["ALB", "SYR", "BUF", "ERI", "DJB", "OBK"])
        }
        if args.contains("--demo-terminal") {   // screenshot/demo: a short terminal-area plan so the map
            flightPlan = FlightPlan(departure: "KBOS", destination: "KPVD",   // auto-frames zoomed-in over
                                    route: ["BOS", "PVD"])                     // Boston Class B + Providence Class C
        }
        // QA/UI-test: park a simulated airplane at a point and height and hold it there
        // (`--hold-ownship 32.2894 -106.9219 16000`). The Simulator's own location supplies a position
        // with NO usable altitude, so every layer that spends height — the glide footprint above all —
        // is untestable there; this is the only way to drive one deterministically.
        //
        // DEBUG ONLY, on purpose. Every other launch affordance here opens a screen; this one publishes
        // a POSITION, and a position the airplane is not at is the one piece of wrong information this
        // app must never be able to show a pilot. Release builds do not contain this branch at all.
        // (`isSimulating` is published throughout regardless, so even here it is never mistaken for
        // real — see `DeviceLocation.holdSimulation`.)
        #if DEBUG
        if let i = args.firstIndex(of: "--hold-ownship"), i + 3 < args.count,
           let lat = Double(args[i + 1]), let lon = Double(args[i + 2]), let alt = Double(args[i + 3]) {
            let here = Coord(lat: lat, lon: lon)
            // Optional TRACK and GROUND SPEED, e.g. `--hold-ownship 37.21 -90.42 16000 30 300`.
            // Added for the convective alert, which has two branches: with no velocity it can only test
            // where the airplane IS, so the projection — the half that warns BEFORE the storm, and the
            // whole point of the feature — was undrivable in the running app and testable only in
            // isolation. A non-numeric next argument (the following flag) simply reads as absent.
            let track = (i + 4 < args.count) ? Double(args[i + 4]) : nil
            let gs = (i + 5 < args.count) ? Double(args[i + 5]) : nil
            Task { @MainActor [weak self] in
                self?.deviceLocation.holdSimulation(at: here, altitudeFtMSL: alt,
                                                    headingDeg: track, groundSpeedKt: gs ?? 0)
            }
        }
        #endif
        if args.contains("--open-route-map") { showRouteMap = true }   // screenshot/demo: open the map at launch
        // The FAA chart is now a layer on the unified route map; `--open-chart` opens it there. Pair with
        // `--chart-layer ifr|vfr|std|sat` to pick the layer and `--chart-center lat,lon` to frame it.
        if args.contains("--open-chart") { showRouteMap = true }
        if args.contains("--open-settings") { showSettings = true }     // screenshot/demo: open Settings at launch
        if args.contains("--open-downloads") { showDownloads = true }   // screenshot/demo: open the Downloads page
        // screenshot/demo: draw an airport's first coded approach on the map (`--preview-proc KBOS`).
        if let i = args.firstIndex(of: "--preview-proc"), i + 1 < args.count {
            previewedProcedure = CIFP.procedures(airport: args[i + 1]).first { $0.kind == "IAP" }
            resolvePreviewedProcedure()   // didSet is inert during init (L8) — resolve the launch preview explicitly
        }
        // QA/screenshot: auto-align + overlay a specific plate on the map (`--preview-plate KBOS 00058IL4R.PDF`).
        // Downloads it, applies the georeference, and frames the map on it so the alignment can be
        // eyeballed against the chart. No-op if the plate/airport is unknown — or if the plate has NO
        // georeference (overlayPlate is georef-only): pick a georeferenced IAP/APD for screenshots.
        if let i = args.firstIndex(of: "--preview-plate"), i + 2 < args.count {
            let icao = args[i + 1], pdf = args[i + 2]
            let openMenu = args.contains("--plate-menu")   // screenshot/demo: also drop the plate menu
            Task { @MainActor [weak self] in
                guard let self, let proc = Procedures.forAirport(icao).first(where: { $0.pdf == pdf }),
                      let url = await PlateStore.ensureOnDisk(proc) else { return }
                self.overlayPlate(proc, airport: icao, pdf: url)   // frames the whole plate via mapFrameRect
                if openMenu { self.showPlateMenu = true }
            }
        }
        // QA/screenshot: open the tapped-airport card for an airport (`--preview-airport KATL`).
        if let i = args.firstIndex(of: "--preview-airport"), i + 1 < args.count {
            let icao = args[i + 1].uppercased()
            if let c = AirportCoordinates.coordinate(icao: icao) {
                Task { @MainActor [weak self] in
                    self?.selectMapObject(IdentifiedObject(kind: .airport, ident: icao, coord: c, onRoute: false))
                }
            }
        }
        // QA/screenshot: open a plate FULL-PAGE in the Plates tab viewer (`--preview-plate-full KATL 00026IL27L.PDF`).
        if let i = args.firstIndex(of: "--preview-plate-full"), i + 2 < args.count {
            selectedTab = .plates; platesAirport = args[i + 1].uppercased(); previewPlatePdf = args[i + 2]
        }
        // QA/screenshot: auto-present the Flight Bag on the Plates tab (`--flight-bag`).
        if args.contains("--flight-bag") { selectedTab = .plates; showFlightBagOnLaunch = true }
        // QA/screenshot: open the app on a specific bottom tab (`--start-tab plates [KBOS]`).
        // Clamped to a tab that actually has a bar item: this parses against the FULL RootTab enum, so
        // `--start-tab transcript` would otherwise land an EFB-only build on a tab the bar does not show.
        if let i = args.firstIndex(of: "--start-tab"), i + 1 < args.count,
           let tab = RootTab(rawValue: args[i + 1]),
           tab != .transcript || Features.transcription {
            selectedTab = tab
            if i + 2 < args.count, !args[i + 2].hasPrefix("-") { platesAirport = args[i + 2].uppercased() }
        }
        // screenshot/demo: show a sample one-tap EFB suggestion banner (`--demo-efb`).
        if args.contains("--demo-efb") {
            efbSuggestion = EFBSuggestion.make(id: "demo",
                                               command: ATCCommand(kind: .directTo, target: "BOSOX", qualifier: ""),
                                               source: "obelisk 3 4 5 cleared direct bosox")
        }
        // screenshot/demo: seed synthetic EONET hazards near the demo route and turn the layer on.
        // `demoHazardsMode` suppresses the live poller (see `syncEONET`) so these seeded events are
        // NOT overwritten by a live NASA fetch — the demo must render offline and on-screen.
        if args.contains("--demo-hazards") {
            demoHazardsMode = true
            showHazards = true
            hazardEvents = EONETEvent.demoEvents()
            hazardsUpdatedAt = Date()
            refreshHazardAlert()   // observers are inert during init — compute the banner explicitly
        }
        // screenshot/UI-test: seed synthetic storm cells on the demo corridor and switch both alert
        // sources on. `demoStormMode` suppresses the two live pollers (see `syncConvective` and
        // `syncRadarCells`) so a real AWC or MRMS fetch cannot land on top of them mid-screenshot.
        // Pair with `--hold-ownship 42.5 -77.0 39000 270 300` to put an airplane on a track into one
        // of them; without a position the alert has nothing to project and the cells draw unemphasised.
        if args.contains("--demo-storms") {
            demoStormMode = true
            convectiveAlertsEnabled = true
            radarStormCellsEnabled = true
            let cells = ConvectiveCell.demoCells()
            convectiveCells = cells.filter { $0.source != .radar }
            radarCells = cells.filter { $0.source == .radar }
            convectiveUpdatedAt = Date()
            radarCellsUpdatedAt = Date()
            refreshConvectiveAlert()   // observers are inert during init — compute the banner explicitly
        }
        // screenshot/demo: seed ADS-B contacts around the demo corridor and hold BOTH live feeds
        // off (`demoTrafficMode`, read by `applyTraffic` and `adsbActive`). Traffic was the one
        // layer with no offline seam, so every staged frame had an empty sky in it — and an empty
        // sky is indistinguishable from a dead feed, which is the distinction this app works
        // hardest to make. Pair with `--hold-ownship 42.5 -77.0 …`; the contacts sit around there.
        if args.contains("--demo-traffic") {
            demoTrafficMode = true
            aircraft = Aircraft.demoTargets()
            aircraftUpdatedAt = Date()
        }
        // screenshot/demo: the flown track behind the airplane (`--demo-track`). Laid back along
        // the reciprocal of `--hold-ownship`'s track, because a held position has no history of its
        // own — see `Breadcrumb.demoTrail`. Without hold-ownship there is nothing to anchor it to,
        // so it does nothing rather than inventing a position.
        if args.contains("--demo-track"), let i = args.firstIndex(of: "--hold-ownship"),
           i + 3 < args.count, let lat = Double(args[i + 1]), let lon = Double(args[i + 2]) {
            let trk = (i + 4 < args.count) ? (Double(args[i + 4]) ?? 90) : 90
            flightRecorder.seedDemoTrail(
                Breadcrumb.demoTrail(to: Coord(lat: lat, lon: lon), trackDeg: trk))
        }
        // screenshot/demo: file the ILS 08L approach into KATL as the active plan (`--demo-approach`),
        // so the route drawn on the chart is the approach being flown rather than an enroute leg.
        // Pair with `--preview-plate KATL 00026IL8L.PDF`, which puts the plate itself on the map, and
        // with `--hold-ownship 33.649 -84.60 3000 95 150` to sit the airplane on final between BAZAR
        // and SCHEL. The four fixes are the published ones, west to east down the 095 course.
        if args.contains("--demo-approach") {
            flightPlan = FlightPlan(departure: "KCLT", destination: "KATL",
                                    route: ["LARII", "JAAJJ", "BAZAR", "SCHEL"])
        }
        // UI-test/demo: present a seeded TFR's detail card (verifies the tap→card path off-network).
        if args.contains("--demo-tfr") {
            let poly = [Coord(lat: 41.3, lon: -71.5), Coord(lat: 41.3, lon: -71.0),
                        Coord(lat: 41.7, lon: -71.0), Coord(lat: 41.7, lon: -71.5)]
            let tfr = TFR(id: "6/6409", type: .hazards, title: "10NM SW BLOCK ISLAND, RI — wildfire suppression.",
                          polygon: poly, floorFt: 0, ceilingFt: 8000, facility: "ZBW", state: "RI",
                          effective: Date(timeIntervalSinceNow: -3600), expires: Date(timeIntervalSinceNow: 86_400))
            let obj = IdentifiedObject(kind: .tfr, ident: tfr.id, coord: tfr.labelCoord ?? Coord(lat: 41.5, lon: -71.25),
                                       onRoute: false, tfr: tfr)
            widgetStore.mapProbe = MapProbeResult(id: "demo-tfr", objects: [obj])
        }
        // screenshot/UI-test: present the Airport Climate sheet on a synthetic climatology (the store
        // returns `PowerClimateStats.demo` under `--demo-climate`, so the charts render with no network).
        // Skipped when `--demo-airport` also presents the airport card (which reaches the charts via its
        // Weather → Historical sub-tab) so the two demo sheets don't fight.
        if args.contains("--demo-climate") && !args.contains("--demo-airport") { showDemoClimate = true }
        // UI-test/demo deep-link: present the KDEN airport card on launch (to exercise the Weather
        // Current/Historical sub-tabs). Sets the object probe directly — no map-focus side effects.
        if args.contains("--demo-airport") {
            let kden = IdentifiedObject(kind: .airport, ident: "KDEN",
                                        coord: Coord(lat: 39.8617, lon: -104.6731), onRoute: false)
            widgetStore.mapProbe = MapProbeResult(id: "demo-airport", objects: [kden])
        }

        #if targetEnvironment(simulator)
        deviceLabel = "CPU (Simulator)"
        let cpuOnly = true
        #else
        let cpuOnly = false
        #endif
        storedCPUOnly = cpuOnly

        // Reclaim disk from any Whisper model folder orphaned by a variant bump (e.g. the old `small/`
        // superseded by `small-v2` in build 21) — only non-current variants are removed, never a live
        // model, so this is safe to run on every launch.
        ModelStore.pruneStaleWhisperVariants()

        // Resolve the model + demo clips. Explicit launch flags (Simulator verification) win;
        // otherwise prefer a model the user has DOWNLOADED into Application Support, then a copy
        // bundled into the app. A TestFlight build ships without the heavy model, so on first
        // launch nothing resolves and we gate on the download onboarding step.
        let explicitModel = value("--model-dir")
        let audioDir = value("--audio-dir") ?? Self.bundledDemoClipsDir()
        self.audioDirPath = audioDir
        // Build the variant→folder map. An explicit --model-dir (Simulator verification) wins and
        // is treated as the "small" slot; otherwise gather every downloaded/bundled variant so the
        // Settings picker can switch between Small and Large at runtime.
        let models = explicitModel.map { ["small": $0] } ?? Self.availableModelDirs()
        self.modelDirs = models
        // Restore the model the user last had active (persisted) when it's still available; else
        // prefer the larger (higher-accuracy) model when present, falling back to small/bundled.
        // ⚠️ `Features.transcription` FIRST. This branch used to be chosen by "is a speech model on
        // disk", which is not the same question in a gated build. Application Support survives an
        // in-place TestFlight update, so a tester who downloaded the 465 MB model under a
        // transcription build and then updated to the EFB build still resolved one here — taking the
        // live-mode branch, setting `detail = "Ready — press Start."`, and rendering that on the map's
        // status strip for a power button the gate had removed. A clean install took the else and
        // looked fine, which is exactly why EFBOnlyChromeUITests (which launches clean) missed it.
        if Features.transcription, let active = Self.preferredActiveModel(from: models) {
            modelSource = explicitModel != nil ? "launch"
                : (ModelStore.downloadedWhisperDir() != nil ? "downloaded" : "bundled")
            // First launch only (no source ever saved): default to the self-contained Replay demo
            // so a fresh install transcribes on the first Start with no network or mic needed. A
            // saved source preference (or an explicit --source) wins on later launches.
            if value("--source") == nil, UserDefaults.standard.string(forKey: "atc.source") == nil,
               audioDir != nil { source = .replay }
            let autostart = args.contains("--autostart")
            if autostart {
                beginModelLoad(models: models, active: active, audioDir: audioDir, autostart: true)
            } else {
                // HEAT: don't touch CoreML at launch. The speech model (potentially a multi-GB compile on
                // first run, and a real CPU/ANE burst every run) now loads on the FIRST Start — launch is
                // just UI + map. The stash is consumed by start(); an explicit Settings model swap or a
                // finished download calls beginModelLoad directly, which clears it.
                pendingModelLoad = (models, active, audioDir)
                liveMode = true
                detail = "Ready — press Start."
            }
        } else if Features.transcription {
            seedSampleData()   // no model yet — populated demo layout behind the download gate
            // Gate the first launch on downloading the required model, unless launched with an
            // explicit flag or the user already chose to skip on a previous launch.
            needsOnboarding = explicitModel == nil && !Self.onboardingDismissed
        } else {
            // EFB-ONLY BUILD. This branch is the one EVERY lean install takes — no speech model ships,
            // so `preferredActiveModel` is nil. Both statements above are wrong here:
            //
            //   * `seedSampleData()` fabricates four invented ATC transmissions and publishes
            //     `status = .live` / `detail = "Transcribing."` plus a passing proof-of-life reading
            //     9.1% WER. It is a SHIPPING path, not a debug one, so without this branch a beta
            //     tester's first launch shows a live transcript of traffic that does not exist.
            //   * `needsOnboarding` would present OnboardingDownloadView as a fullScreenCover — a
            //     speech-model download wall headlined "On-device ATC transcription" — as the very
            //     first screen of an EFB beta.
            //
            // Leave the engine idle and say nothing. `detail` stays empty rather than "Ready — press
            // Start": there is no Start button in this build.
            status = .idle
            detail = ""
            // A fresh install no longer passes through onboarding, and `finishOnboarding()` was the ONLY
            // seeder of the What's-new baseline. Seed it here or `evaluateWhatsNew()` at the end of init
            // reads lastSeen == 0 and greets a first-time beta tester with the entire back catalogue.
            if UserDefaults.standard.object(forKey: Self.lastSeenBuildKey) == nil { markWhatsNewSeen() }
        }
        didFinishInit = true   // from here, a showDebug toggle may add the debug widgets
        // Bring back an engine-out engagement the app died holding, so the undo the no-confirm engage
        // is justified by survives a jettison. Reconciled immediately: if the plan on disk no longer
        // flies to the engaged field (the pilot re-filed in another session), the banner would be
        // asserting a course that isn't loaded, so it drops instead.
        if let restored = NRSTEngagement.load() {
            nrstEngagement = restored
            reconcileNRSTEngagement()
        }
        // Feed the flight recorder the merged GPS (it never opens its own CoreLocation session). Surface a
        // flight that was awaiting its save prompt at a crash so it isn't lost.
        flightRecorder.fixProvider = { [weak self] in self?.currentBreadcrumbFix() }
        if let recovered = flightRecorder.recoveredPendingSave { pendingLoggedFlight = recovered }
        // Keep the position-dependent pollers centered on the aircraft as it flies (each throttled by
        // its own distance edge).
        //
        // ⚠️ THIS IS THE **DEVICE GPS** MOVEMENT EDGE, AND IT IS THE ONLY ONE MOST PILOTS HAVE. The
        // other one lives in `stratuxGPS.didSet` and fires only when an in-cockpit box is connected —
        // so anything hung solely off that edge silently does nothing for everybody flying on the
        // iPad's own GPS. `maybeRecentreRadarCells` in particular would never run, and the MRMS window
        // would stay where it was first decoded for the whole flight; the storm projection would
        // likewise only refresh when a new bulletin landed, every five minutes, rather than as the
        // aircraft closed on a cell.
        deviceCoordCancellable = deviceLocation.$coord
            // Deferred to the next main-actor turn: @Published fires in willSet, so reading
            // presentPosition synchronously here would see the PRE-update (still-nil-on-first-fix)
            // coordinate and never start the poller. After the hop the coord is assigned, so the first
            // fix reliably (re)centers ADS-B on the aircraft.
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.recenterADSBIfMoved()
                    self?.maybeRefreshHazardAlertForMovement()
                    self?.maybeRefreshConvectiveForMovement()
                    self?.maybeRecentreRadarCells()
                    self?.rearmConstraintWarningIfPassed()
                }
            }
        // ⚠️ THE ALERT THAT ASKED FOR THE WIND HAS ALREADY FINISHED BY THE TIME IT ARRIVES. A GFS fetch
        // takes seconds at best and minutes on a cockpit hotspot, and `refreshConvectiveAlert` reads
        // whatever field is in hand at the instant it runs. Without this edge the raised clearance would
        // wait for the next bulletin (five minutes), radar frame (two) or two miles of travel — which is
        // exactly the window in which a pilot who has just flown into range of a storm is deciding
        // whether they are clear of it. Deferred to the next main-actor turn for the same reason the
        // device-coord edge is: @Published fires in willSet, so a synchronous read here would still see
        // the old field.
        windFieldCancellable = windAloft.$fieldSet
            .sink { [weak self] _ in Task { @MainActor in self?.refreshConvectiveAlert() } }
        observeGPSIntegrity()   // mirror the integrity verdict + stamp it onto the transcript log
        observePlates()
        // Bring the traffic providers in line with the restored state: the Stratux link is decoupled
        // from Start (see `stratuxTrafficActive`), so an enabled link must connect at launch — nothing
        // else fires an edge on a plain foreground launch (`scenePhaseActive` starts true, making the
        // first `.active` scene-phase change a no-op). Harmless when everything is off.
        syncTraffic()
        syncEONET()      // same launch edge for a restored hazards toggle
        syncTFRs()       // and a restored TFR toggle
        syncConvective() // and the storm alert, which is ON unless the pilot turned it off
        syncRadarCells()
        // ⚠️ The radar needs the SAME launch edge and was the one poller missing it: with the layer
        // persisted ON, nothing started RainViewer until the pilot toggled it off and on, so the map
        // sat on "Loading radar…" for the whole session. Same class as the traffic-pill lie — a
        // restored toggle is not an edge, so every poller must be reconciled explicitly here.
        syncRadar()
        syncWind()       // and the wind overlay, for exactly the same reason
        // Seed the renderer's statics from the persisted trims. A `didSet` does NOT fire for the value an
        // initialiser assigns, so without this the pilot's saved sprite size and contrast were silently
        // 1.0 for the whole session and only took effect after they touched the slider — the same class of
        // bug as the radar layer that never started until it was toggled (build 99).
        WindParticleRenderer.sizeScale = Float(windSizeScale)
        WindRamp.opacityScale = Float(windOpacityScale)
        refreshTripStats()   // seed the flight-plan strip's stats row from the restored plan
        // Under thermal pressure the map flattens its terrain + pauses network layers (it is NEVER torn
        // down). `--thermal` (QA-only, non-persisting) forces the state so the graceful degradation is
        // verifiable in the simulator, where ProcessInfo.thermalState can't be driven.
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            Task { @MainActor in self?.applyThermal(serious: hot) }
        }
        if args.contains("--thermal") { thermalSerious = true }
        // The ranked off-field list is developer-only from build 110, and a floating panel's
        // visibility PERSISTS — a list left open in 109 would reappear on the first launch of 110,
        // naming ground the map no longer draws. `didSet` does not run at launch, so do it here.
        if !offFieldLayerAvailable { widgetStore.dismiss(.landable) }
        evaluateWhatsNew()     // decide whether to greet this launch with the "What's new" popup
    }

    var palette: Palette { theme.palette }
    var isRunning: Bool { status == .live || status == .connecting || status == .starting }
    /// A REAL capture session is live (a model is loaded and running) — as opposed to the model-less
    /// demo, which shows `.live` but has no audio source bound. Used to lock the input-source picker
    /// only when switching would actually strand the pipeline on the old provider.
    var isLiveCapturing: Bool { isRunning && liveMode }
    /// Friendly name for the status badge / sidebar (maps the raw id, e.g. "cleanturbo" → "Large V2").
    /// While a model is loading it shows the model being LOADED, so a slow first load doesn't keep the
    /// widgets showing the previous/default model ("Small") the whole time.
    var activeModelLabel: String { ModelCatalog.shortLabel(forID: loadingModel ?? activeModel) }

    /// A compact one-line description of what the app is doing right now, for the battery sampler to tag
    /// each reading with — so a drain spike can be attributed to transcription vs map vs GPS vs Stratux.
    var batteryActivityTag: String {
        var parts: [String] = []
        if standby { parts.append("standby") }
        else if isLiveCapturing { parts.append("xcribe:\(source.rawValue)") }
        else if isRunning { parts.append("demo") }
        else { parts.append("idle") }
        if selectedTab == .map { parts.append("map:\(chartLayer.rawValue)\(mapBackgroundEnabled ? "+base" : "")") }
        else { parts.append("tab:\(selectedTab.rawValue)") }
        if stratuxStatus == .connected { parts.append("stratux") }
        if deviceLocation.coord != nil { parts.append("gps") }
        if thermalSerious { parts.append("HOT") }
        // WHY the map engine is what it is (mk == classic MKMapView, the idle-CPU suspect): a chosen toggle
        // vs a latched render-stall fallback vs MapLibre actually running. Rides in the exported activity CSV.
        let eng = !useMapLibreMap ? "mk(off)" : (mapLibreRenderFailed ? "mk(stalled)" : "ml")
        parts.append("eng:\(eng)")
        return parts.joined(separator: " ")
    }

    /// The full per-sample battery snapshot — attributes the drain to subsystems (map engine + render count →
    /// fps, transcription/ANE, pollers, GPS) so the diagnostics can isolate "map redrawing continuously" from
    /// "Whisper inference" instead of a single opaque %/hr.
    var batterySnapshot: BatteryActivitySnapshot {
        BatteryActivitySnapshot(
            tag: batteryActivityTag,
            mapEngine: (useMapLibreMap && !mapLibreRenderFailed) ? "maplibre" : "mk",
            transcribing: transcribing,
            renderCount: renderMeter.count,
            pollersActive: scenePhaseActive && !thermalSerious,
            gpsActive: deviceLocation.coord != nil,
            stratux: stratuxStatus == .connected)
    }

    // MARK: live wiring

    /// Build a session for `active` and (on success) make it the live one. Returns false if the model
    /// can't be loaded or the swap was superseded — in which case **nothing is torn down**, so the
    /// previously-loaded model keeps working. A big model (e.g. Large V2) can take a long time, or
    /// stall, to load the first time CoreML compiles it; the old session stays usable throughout and
    /// is only released once the new one is fully built (see `switchModel`'s watchdog + generation).
    @discardableResult
    private func setupLive(models: [String: String], active: String, audioDir: String?, cpuOnly: Bool,
                           autostart: Bool, preserveHistory: Bool = false, generation: Int? = nil,
                           deferLLM: Bool = false) async -> Bool {
        guard let modelDir = models[active] else { detail = "Model unavailable."; return false }
        // Snapshot the visible transcript so the new session can adopt it (a swap isn't destructive to
        // history). The OLD session keeps running/loaded until the new model is confirmed loaded.
        let savedRecords = records
        let savedStats = stats
        let engine = TranscriberEngine(models: models, defaultModel: active,
                                       fallbackModel: models["small"] != nil ? "small" : active,
                                       adaptive: false, cpuOnly: cpuOnly)
        let transcriber = ATCTranscriber(modelFolder: modelDir, cpuOnly: cpuOnly)
        do {
            try await transcriber.load()
            // Superseded by a newer switch while this compile ran? Bail before building anything else,
            // so an abandoned load stops consuming resources as soon as its CoreML step returns.
            if let generation, generation != modelSwapGeneration { return false }
            modelLoadError = nil
            // Share the just-loaded model with the engine so the performance check reuses it instead of
            // compiling a SECOND resident copy (two big models in memory at once).
            await engine.adopt(transcriber, name: active)
        } catch {
            // Only the current (or generation-less init/download) load may write status — a superseded
            // load that fails late must not flash a stale "failed" over the newer selection.
            if generation == nil || generation == modelSwapGeneration {
                modelLoadError = error.localizedDescription
                detail = "Model failed to load: \(error.localizedDescription)"
            }
            return false                          // old session/engine untouched → still usable
        }

        // Build the new context + corrector into LOCALS first (no `self.*` mutation yet) so a swap that
        // is superseded mid-load — or whose model loaded but is no longer wanted — can be discarded
        // without disturbing the live session. Load a facility config so the corrector vocabulary +
        // RAG retrieval have data (shipping default KDFW; a typed airport overrides it).
        // QW1: only load a facility config when the user actually named an airport. Defaulting to KDFW
        // primed Whisper with DFW runways/fixes/TRACON on ANY feed (e.g. a KBOS internet stream),
        // biasing the decode toward the wrong runway numbers + facility names. No airport → neutral
        // ATC prompt, which can't mislead.
        let cfg = airport.isEmpty ? nil : (try? AirportConfig.load(named: airport.lowercased()))
        let feedKey = cfg?.streams?.keys.sorted().first
        // Nationwide CIFP grounding (fixes/ILS + the SlotSnap lookup) from the TYPED airport is limited to
        // the internet feed, where the user explicitly names the facility for that stream. On an in-cockpit
        // feed the typed field can be stale (feed + airport are independent persisted fields), so it must
        // NOT drive deterministic SlotSnap edits on live audio from elsewhere — those feeds instead ground
        // DYNAMICALLY on the surrounding GPS vicinity, pushed live via `syncGrounding`/`setGroundingAirports`
        // (NOT baked in here: GPS may not have a fix yet at build time, and the aircraft moves). Curated
        // configs (KDFW/KJFK) still ground on any source, unchanged.
        let groundIdent = (source == .liveFeed && !airport.isEmpty) ? airport : nil
        let context = ATCContext(config: cfg, feedKey: feedKey, groundingIdent: groundIdent)
        // Seed the filed flight plan (Electronic Flight Bag) before the pipeline starts using the
        // context, so the first transmission's LLM correction already sees the pilot's own callsign,
        // airports, and route. Live edits afterward go through `pushFlightPlanContext`.
        if let fp = flightPlan {
            context.setFlightPlan(block: fp.contextBlock, vocab: fp.vocabTerms)
            let pr = PlateIndex.priming(for: PlateBag.routeAirports(fp))   // route's chart freqs/fixes
            context.setPlatePriming(promptLine: pr.promptLine, block: pr.block)
        }
        // Seed the traffic epoch into the fresh context so clear-ordering survives the rebuild, then
        // re-seed the last FRESH ADS-B snapshot so a model swap doesn't blank traffic context until
        // the next poll (~5s). The read-site expiry self-expires it if the poller doesn't return.
        context.clearTraffic(epoch: trafficEpoch)
        if trafficActive, !aircraft.isEmpty, let at = aircraftUpdatedAt,
           Date() < at.addingTimeInterval(adsbTrustWindow) {
            let (block, vocab) = Self.trafficContext(aircraft)
            context.setTraffic(block: block, vocab: vocab,
                               expiry: at.addingTimeInterval(adsbTrustWindow), epoch: trafficEpoch)
        }

        // Build/reuse the optional slow-tier LLM off the main actor. The GGUF loads at most once per
        // app run (cached), so a whisper-model swap no longer reloads ~400 MB off disk. (`currentCorrector`
        // reads `self.liveContext` lazily at transcribe time, so building it before the commit is fine.)
        // `deferLLM` (cold launch) skips it entirely — nothing transcribes before Start, so the ~400 MB
        // load is pure launch heat; `start()` builds it via `rebuildLLM` the moment the pilot transcribes.
        let llm = deferLLM ? nil : await makeLLMCorrector(knowledge: context.knowledge, feedKey: feedKey)

        // The experimental "guess speaker by voice" toggle selects the neural ECAPA backend. Load its
        // 80 MB Core ML model OFF the main actor (mirroring makeLLMCorrector) and INJECT it, so the
        // pipeline's actor init never blocks the UI thread. nil → the default MFCC backend.
        let embedder = acousticFillEnabled
            ? await Task.detached(priority: .utility) { CoreMLSpeakerEmbedder() }.value
            : nil
        let ecapaActive = embedder?.isAvailable == true

        let pipeline = LivePipeline(transcriber: transcriber, context: context,
                                    preprocessor: livePreprocessor(),
                                    corrector: currentCorrector(), llm: llm,
                                    gateEnabled: skipWhenConfident, gateSensitivity: gateSensitivity,
                                    diarizationEnabled: diarizationEnabled,
                                    deadAirFilterEnabled: deadAirFilterEnabled,
                                    embedder: embedder,
                                    vadConfig: VADConfig(squelchAuto: squelchAuto,
                                                         squelchLevel: Float(manualSquelch),
                                                         calibratedGateRMS: squelchAuto ? nil : calibratedGateRMS))
        let session = TranscriptionSession(pipeline: pipeline)
        if preserveHistory { session.adopt(records: savedRecords, stats: savedStats) }  // survive a model swap

        // Commit point. If a newer switch superseded this one while the model (or the LLM) was loading,
        // discard this result — nothing above touched `self.*`, so the live session is unaffected.
        if let generation, generation != modelSwapGeneration { return false }

        // Now that the new session is fully built, release the OLD one (severing its UI bindings +
        // freeing the old whisper model) and wire the new one in. Doing this only AFTER the load means
        // there is never a window with no usable model.
        let oldSession = self.session
        self.session = nil
        self.feedKey = feedKey
        self.liveContext = context
        refreshEFBGrounding()   // L4: the live airport ident just changed → rebuild the EFB grounding cache
        // Rewire the UI mirror to the NEW session. Tear the OLD subscriptions down FIRST (L5): the
        // former `.assign(to: &$…)` bindings were never cancelled across a swap, so `oldSession.stop()`
        // below (which publishes `.stopped`) clobbered the just-committed new session's status. The
        // session is @MainActor, so a `.sink` delivers identically (including the initial replay).
        sessionCancellables.removeAll()
        session.$records.sink { [weak self] in self?.records = $0 }.store(in: &sessionCancellables)
        // Phase 4: interpret each finished transmission for a one-tap EFB suggestion (fires only on the
        // latest new record; the interpreter itself gates on controller-role + ownship, and only proposes).
        efbCancellable = session.$records.sink { [weak self] recs in self?.interpretForEFB(recs) }
        session.$status.sink { [weak self] in self?.status = $0 }.store(in: &sessionCancellables)
        session.$stats.sink { [weak self] in self?.stats = $0 }.store(in: &sessionCancellables)
        session.$inputLevel.sink { [weak self] in self?.inputLevel = $0 }.store(in: &sessionCancellables)
        session.$transcribing.sink { [weak self] in self?.transcribing = $0 }.store(in: &sessionCancellables)
        session.$transcribeStartedAt.sink { [weak self] in self?.transcribeStartedAt = $0 }.store(in: &sessionCancellables)
        // Match the fill-guard distance to the ACTUAL backend that loaded (ECAPA vs the MFCC fallback),
        // then apply the persisted toggle — order matters so a fill re-fuse uses the right scale.
        session.setFillDistance(ecapaActive ? SpeakerModel.ecapaFillMax : SpeakerModel.mfccFillMax)
        session.setAcousticFill(acousticFillEnabled)
        self.session = session
        self.engine = engine
        self.modelDirs = models
        self.activeModel = active
        UserDefaults.standard.set(0, forKey: "atc.modelCorruptCount.\(active)")   // a clean load clears the strike count
        self.llmDeferred = deferLLM   // built lazily on the first Start (kept off the launch path for heat)
        // Stop the old session's source explicitly. `TranscriptionSession` has no deinit and its
        // run-loop Task strongly holds the pipeline + source, so dropping the reference alone would
        // NOT stop a source the user restarted during the watchdog-freed window (leaking a live feed /
        // network stream / hot mic). stop() no-ops when it was already stopped (the normal swap path).
        oldSession?.stop()

        // A flight-plan edit made WHILE the model was compiling (the await above) was routed to the OLD
        // session/context; the freshly-built context only has the entry-time snapshot. Re-push the
        // current plan now that the new session + context are committed, so the edit isn't lost.
        pushFlightPlanContext()
        pushPlatePriming()

        if let audioDir { clips = (try? Self.loadClips(audioDir)) ?? [] }
        detail = clips.isEmpty ? "Model ready (no demo clips)." : "Ready — press Start."
        // `loadStartIntent` catches a Start pressed WHILE this load was compiling (a Settings switch, or
        // a second tap during the deferred first load) — commit capture even if this load itself began
        // without the autostart flag.
        if autostart || loadStartIntent {
            loadStartIntent = false     // intent consumed — a later benign load must not autostart
            if standby {
                // The model finished compiling while the user parked us in Standby. Do NOT run capture
                // behind the "Standby — capture paused" overlay — arm Resume so exitStandby() begins it
                // (mirrors enterStandby's resumeSource contract) (M14).
                resumeSource = source
            } else if scenePhaseActive {
                // Only resume capture if we're on screen. If the model finished compiling while the app
                // was backgrounded, do NOT start Whisper + the (Stratux) audio pipeline in the background
                // — that would run the AI hot with the screen off. Defer via the same background-resume
                // path the scene-phase handler uses; it restarts on foreground.
                start(resuming: preserveHistory)
            } else {
                backgroundResumeSource = source; backgroundPaused = true
            }
        }
        return true
    }

    // MARK: correction

    private var correctionConfig: CorrectionConfig {
        var c = CorrectionConfig()
        c.enabled = correctionEnabled
        c.llmBackend = correctionEnabled ? llmBackend : .off
        return c
    }

    /// Build the fast inline corrector from the current toggles + the live airport vocab:
    /// `NullCorrector` when off, else repetition collapse + the deterministic vocab/number fixer.
    private func currentCorrector() -> Corrector {
        buildCorrector(config: correctionConfig, vocab: { [weak self] in self?.liveContext?.vocab() ?? [] })
    }

    /// Rebuild and hot-swap the fast inline corrector into the running session (a toggle changed).
    private func rebuildCorrector() {
        session?.setCorrector(currentCorrector())
    }

    /// Push the confidence-gate settings into the running session (a toggle/sensitivity changed).
    private func applyGate() {
        session?.setGate(enabled: skipWhenConfident, sensitivity: gateSensitivity)
    }

    /// Push the squelch (auto / manual threshold) into the running VAD (a Settings change).
    private func applySquelch() {
        session?.setSquelch(auto: squelchAuto, level: Float(manualSquelch),
                            calibratedGateRMS: squelchAuto ? nil : calibratedGateRMS)
    }

    // MARK: - Mic squelch calibration
    // Guided two-step measurement: record the room's ambient noise, then record the user speaking, and
    // set the squelch to a gate between the two (via `SquelchCalibration`). This hands the threshold a
    // real measurement of THIS device + room instead of a guessed constant — the reliable fix for a
    // mic whose ambient the auto floor can't perfectly separate. Device-only (needs a real mic).

    enum CalibrationStage: Equatable {
        case idle              // ready to record ambient (step 1)
        case measuringAmbient
        case ambientDone       // ambient captured, ready to record the voice (step 2)
        case measuringVoice
        case success(gate: Float)
        case failed(String)
    }
    @Published var calibrationStage: CalibrationStage = .idle
    @Published var showMicCalibration = false
    private var calibrationAmbientRMS: Float?
    /// The in-flight measurement (cancelled by resetCalibration so a dismissed/retried flow can't keep
    /// the mic engine running or write a stale result).
    private var calibrationTask: Task<Void, Never>?

    /// Calibration and a live run can't share the audio engine, so it's only offered while stopped.
    var canCalibrateMic: Bool { !isRunning }

    /// Step 1 — capture the room's background level (requests mic permission on first use).
    func recordCalibrationAmbient() {
        guard !isRunning else { calibrationStage = .failed("Stop the feed before calibrating."); return }
        guard calibrationStage == .idle || isFailed else { return }   // reject re-entry (double-tap)
        calibrationStage = .measuringAmbient   // flip synchronously so the button is replaced at once
        requestMicPermission { [weak self] granted in
            guard let self, self.calibrationStage == .measuringAmbient else { return }
            guard granted else {
                self.calibrationStage = .failed("Microphone access is off. Enable it in Settings › Obelisk › Microphone.")
                return
            }
            AudioSessionManager.activate(recording: true)
            self.calibrationTask = Task { @MainActor in
                do {
                    let rms = try await MicCalibrator.measureRMS(seconds: 2.0)
                    guard !Task.isCancelled, case .measuringAmbient = self.calibrationStage else { return }
                    self.calibrationAmbientRMS = rms
                    self.calibrationStage = .ambientDone
                } catch {
                    guard !Task.isCancelled else { return }
                    AudioSessionManager.deactivate()
                    self.calibrationStage = .failed("Couldn't read the microphone — make sure it isn't muted or used by another app.")
                }
            }
        }
    }

    /// Step 2 — capture the user's voice and, if it's clearly louder than the room, set the squelch.
    func recordCalibrationVoice() {
        guard !isRunning, calibrationStage == .ambientDone, let ambient = calibrationAmbientRMS else { return }
        calibrationStage = .measuringVoice
        AudioSessionManager.activate(recording: true)   // re-establish in case the app backgrounded between steps
        calibrationTask = Task { @MainActor in
            defer { if !self.isRunning { AudioSessionManager.deactivate() } }
            do {
                let voice = try await MicCalibrator.measureRMS(seconds: 3.0)
                guard !Task.isCancelled, case .measuringVoice = self.calibrationStage else { return }
                guard let gate = SquelchCalibration.gate(ambientRMS: ambient, speechRMS: voice) else {
                    self.calibrationStage = .failed("Your voice wasn't clearly louder than the background. Speak normally a bit closer to the device, or move somewhere quieter, and try again.")
                    return
                }
                // Apply the ABSOLUTE calibrated gate (uncapped) as the manual squelch, and move the slider
                // to reflect it (clamped for display). Persisted via the didSet chain → the running / next
                // mic session picks it up. `suppressCalibrationClear` keeps the slider move from wiping it.
                self.calibratedGateRMS = gate
                self.squelchAuto = false
                self.suppressCalibrationClear = true
                self.manualSquelch = Double(min(1, gate / VADSegmenter.manualGateMaxRMS))
                self.suppressCalibrationClear = false
                self.applySquelch()
                self.calibrationStage = .success(gate: gate)
            } catch {
                guard !Task.isCancelled else { return }
                self.calibrationStage = .failed("Couldn't read the microphone — make sure it isn't muted or used by another app.")
            }
        }
    }

    /// Reset the flow (sheet open/close/retry): cancel any in-flight measurement and release the session.
    func resetCalibration() {
        calibrationTask?.cancel()
        calibrationTask = nil
        calibrationStage = .idle
        calibrationAmbientRMS = nil
        if !isRunning { AudioSessionManager.deactivate() }
    }

    private var isFailed: Bool { if case .failed = calibrationStage { return true }; return false }

    private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        #if os(iOS)
        AVAudioApplication.requestRecordPermission { granted in Task { @MainActor in completion(granted) } }
        #else
        completion(true)
        #endif
    }

    /// Push the filed flight plan into the running correction context (or clear it). Called when
    /// the plan changes; the initial value is seeded directly onto the context in `setupLive`.
    func pushFlightPlanContext() {
        session?.setFlightPlanContext(block: flightPlan?.contextBlock ?? "",
                                      vocab: flightPlan?.vocabTerms ?? [])
    }

    /// Prime the decode + corrector with the frequencies/fix idents printed on the filed route's plates
    /// (`PlateIndex`, distilled from the offline OCR corpus). Empty payload clears it when no plan/route.
    func pushPlatePriming() {
        let airports = PlateBag.routeAirports(flightPlan)
        let p = PlateIndex.priming(for: airports)
        session?.setPlatePriming(promptLine: p.promptLine, block: p.block)
    }

    // MARK: - EFB command interpreter (Phase 4, suggest-and-confirm; NASA/JPL Power-of-10 style)

    /// Interpret the most-recent finished transmission as a possible one-tap EFB suggestion. Fires only
    /// for a CONTROLLER transmission addressed to the pilot's own aircraft, and only PROPOSES — accepting
    /// is a separate tap (`acceptEFBSuggestion`). Every guard is a parameter/state check with recovery.
    func interpretForEFB(_ records: [TranscriptRecord]) {
        guard efbSuggestionsEnabled else { return }
        guard let latest = records.last else { return }
        guard latest.id != lastEFBRecordID else { return }        // one interpretation per transmission
        lastEFBRecordID = latest.id
        guard let plan = flightPlan, !plan.callsign.isEmpty else { return }   // no ownship → never act
        // Ownship identity from the filed callsign + aircraft type. It recognizes the standard ATC
        // abbreviations of the pilot's OWN tail ("Seneca 25T", "November 8 9 2 5 Tango", "8925T") — but
        // only when ownship is ADDRESSED (transmission-initial or before an instruction), never merely
        // mentioned to another aircraft. Matching one known callsign keeps abbreviation safe.
        let identity = OwnshipIdentity(callsign: plan.callsign, aircraftType: plan.aircraftType,
                                       spokenCallsign: ownshipSpokenTokens(plan.callsign))
        guard identity.isValid else { return }
        withdrawIfTakenBack(by: latest, own: identity)     // before the role: a bare cancellation is tagged "pilot"
        guard latest.role == .controller else { return }   // content role (a clearance's text is controller)
        guard identity.isAddressed(inNormalized: latest.normalizedDisplay) else { return }
        // EFB grounding (fixes/airports/SIDs/STARs) is fetched from CIFP (SQLite) — do it OFF the main
        // thread and CACHE it, keyed on (airport ident, flight plan), instead of running four SQLite
        // scans on the main actor per transmission (L4). A miss (cache stale/absent) refreshes async
        // and skips THIS transmission — miss-safe: the FIRST addressed clearance right after an airport
        // or plan change may not fire (documented), every one after uses the fresh cache.
        guard let cache = efbGroundingCache, cache.ident == efbActiveIdent(), cache.plan == plan else {
            refreshEFBGrounding()
            return
        }
        guard let command = ATCCommandParser.parse(latest.normalizedDisplay, grounding: cache.grounding,
                                                   addressee: identity.addressee(airlineStarts: efbAirlineStarts())) else { return }
        assert(!command.target.isEmpty, "parser returned an empty target")
        efbSuggestion = EFBSuggestion.make(id: latest.id.uuidString, command: command, source: latest.display)
        // Accepting an approach clearance now resolves published holds, which walks the nav table for
        // the local magnetic variation — and the first touch of `NavDatabase` decodes a ~3 MB JSON.
        // On the accept tap that decode would land on the MainActor. Warm it off-main while the
        // banner is on screen instead: the pilot reads it for seconds before tapping, so by then the
        // table is resident and accept stays cheap.
        if command.kind == .clearedApproach {
            Task.detached(priority: .userInitiated) { _ = NavDatabase.count }
        }
    }

    /// Take down an offered clearance once a later transmission cancels it. MISSED asks its question the same way,
    /// but the pilot asked that one, and a cancelled approach is a reason to fly it.
    private func withdrawIfTakenBack(by r: TranscriptRecord, own: OwnshipIdentity) {
        guard let offered = efbSuggestion, !offered.id.hasPrefix("missed-") else { return }
        guard own.isTakenBack(byNormalized: r.normalizedDisplay, namesAnAircraft: r.callsign != nil,
                              fromPilot: r.role == .pilot) else { return }
        NSLog("Obelisk: EFB suggestion withdrawn, taken back on the radio: kind=%@ target=%@",
              offered.instruction.kind.rawValue, offered.instruction.target)
        efbSuggestion = nil
    }

    /// The airport ident EFB grounding resolves against — the live context's, else the picker's.
    private func efbActiveIdent() -> String { liveContext?.airportIdent ?? (airport.isEmpty ? "" : airport) }

    /// Rebuild the EFB grounding cache off-main for the current (ident, plan). Epoch-guarded so a
    /// superseding refresh (airport/plan change mid-build) discards a stale result. On a matching
    /// epoch return, `self.flightPlan` is unchanged (a plan change would have bumped the epoch), so
    /// it is the plan this grounding was built from.
    private func refreshEFBGrounding() {
        guard let plan = flightPlan else { efbGroundingCache = nil; return }
        let ident = efbActiveIdent()
        efbGroundingEpoch += 1
        let epoch = efbGroundingEpoch
        let routeIdents = plan.fullRoute.prefix(256).map { $0.ident }
        let endpoints = [plan.departure, plan.destination, plan.alternate]
        Task.detached { [weak self] in
            let grounding = Self.buildEFBGrounding(ident: ident, routeIdents: routeIdents, endpointAirports: endpoints)
            await MainActor.run { [weak self] in
                guard let self, self.efbGroundingEpoch == epoch, let plan = self.flightPlan else { return }
                self.efbGroundingCache = (ident, plan, grounding)
            }
        }
    }

    /// Build the EFB command grounding from CIFP + the filed route/endpoints. Pure + nonisolated so
    /// it runs off the main actor (a single CIFP procedures scan is split into SID/STAR in one pass).
    /// Every loop is statically bounded (rule 2); idents are uppercased + de-duped (Set/insert).
    nonisolated static func buildEFBGrounding(ident: String, routeIdents: [String],
                                              endpointAirports: [String]) -> ATCCommandParser.Grounding {
        var fixes = Set<String>()
        if !ident.isEmpty {
            for fix in CIFP.fixes(airport: ident).prefix(1024) { fixes.insert(fix.uppercased()) }
        }
        for id in routeIdents.prefix(256) where !id.isEmpty { fixes.insert(id.uppercased()) }

        var airports = Set<String>()
        for icao in endpointAirports.prefix(3) where !icao.isEmpty { airports.insert(icao.uppercased()) }

        var sids: [String] = [], stars: [String] = []
        var seenSid = Set<String>(), seenStar = Set<String>()
        var approachRunways = Set<String>()          // bare runway NUMBERS with a published approach
        if !ident.isEmpty {
            for proc in CIFP.procedures(airport: ident).prefix(2048) {   // ONE scan, split by kind
                if proc.kind == "SID", seenSid.insert(proc.ident).inserted { sids.append(proc.ident) }
                else if proc.kind == "STAR", seenStar.insert(proc.ident).inserted { stars.append(proc.ident) }
                else if proc.kind == "IAP", proc.runway.count >= 2 {
                    approachRunways.insert(String(proc.runway.uppercased().prefix(2)))   // "16L" -> "16"
                }
            }
        }
        assert(fixes.allSatisfy { !$0.isEmpty }, "known fixes must be non-empty (malformed CIFP/route row?)")
        assert(sids.allSatisfy { !$0.isEmpty } && stars.allSatisfy { !$0.isEmpty }, "procedure idents must be non-empty")
        return ATCCommandParser.Grounding(fixes: fixes, airports: airports, sids: sids, stars: stars,
                                          approachRunways: approachRunways)
    }

    /// The filed callsign spelled as NORMALIZED spoken tokens via the knowledge base (airline telephony +
    /// spelled tail) — an extra full-form variant for `OwnshipIdentity` (esp. airline callsigns, whose
    /// telephony name it can't derive alone). Empty when the live knowledge base isn't available yet.
    private func ownshipSpokenTokens(_ callsign: String) -> [String] {
        guard let knowledge = liveContext?.knowledge else { return [] }
        let spoken = ATCContext.spokenCallsign(callsign, knowledge: knowledge)
        guard !spoken.isEmpty else { return [] }
        let toks = ATCNormalize.normalize(spoken).split(separator: " ").map(String.init)
        return toks.count <= ATCCommandParser.maxCallsignTokens ? toks : []
    }

    /// The words that BEGIN any callsign (airline telephony first-words + "november" + GA type words) —
    /// used by the positional binding to find where the NEXT aircraft is addressed. Empty-safe.
    private func efbAirlineStarts() -> Set<String> {
        guard let knowledge = liveContext?.knowledge else { return ["november"] }
        return efbCallsignStarts(knowledge)
    }

    /// The words that begin a callsign — airline telephony first-words + "november" + GA type words. Used
    /// to detect where each aircraft is addressed. Statically capped (rule 2).
    private func efbCallsignStarts(_ knowledge: ATCKnowledgeBase) -> Set<String> {
        var starts: Set<String> = ["november"]
        for name in knowledge.airlineTelephony.values.prefix(8192) {
            if let head = name.lowercased().split(separator: " ").first { starts.insert(String(head)) }
        }
        for word in SlotSnap.gaCallsignWords.prefix(256) { starts.insert(word) }
        return starts
    }

    /// Load the coded procedure identified by (kind, ARINC ident) at the active airport (EFB SID/STAR
    /// clearance), and say what happened. The row is chosen by `ProcedureRowChoice`, never the first one:
    /// that is alphabetical, and for many departures it is an exit ATC did not give. Bounded (rule 2).
    private func loadProcedureByIdent(kind: String, ident: String) -> ProcedureRowChoice {
        let apt = efbActiveIdent()
        guard !ident.isEmpty, !apt.isEmpty else { return .notPublished }
        let rows = CIFP.procedures(airport: apt).prefix(2048).filter { $0.kind == kind && $0.ident == ident }
        let fix = kind == "SID" ? flightPlan?.route.first : flightPlan?.route.last
        let choice = ProcedureRowChoice.choose(rows: rows, connectingFix: fix) { row in
            CIFP.legs(procedureID: row.id).prefix(256).map(\.fix)
        }
        if case .load(let row) = choice { loadProcedure(row) }
        return choice
    }

    /// Is the procedure a load-accept requested now actually present in the plan? Checks the target
    /// SLOT, so re-accepting an approach/SID/STAR that was already loaded reads as loaded (no-change),
    /// while a genuinely-not-published target reads as not-loaded. Approach is matched on runway number
    /// (loadApproachForRunway keys on runway, not the coded ident the pilot never spoke).
    private func isProcedureLoaded(kind: ATCInstructionKind, target: String) -> Bool {
        switch kind {
        case .loadSID:   return flightPlan?.departureProcedure?.ident.caseInsensitiveCompare(target) == .orderedSame
        case .loadStar:  return flightPlan?.arrivalProcedure?.ident.caseInsensitiveCompare(target) == .orderedSame
        case .clearedApproach:
            guard let rwy = flightPlan?.approachProcedure?.runway, rwy.count >= 2 else { return false }
            return rwy.prefix(2) == target.prefix(2)
        default:         return true
        }
    }

    /// Apply the pending suggestion via existing, reversible mutators, then clear it. The kind switch is
    /// exhaustive (total). Validates there is a suggestion + a non-empty target (rule 7).
    func acceptEFBSuggestion() {
        guard let suggestion = efbSuggestion else { return }
        let ins = suggestion.instruction
        guard !ins.target.isEmpty || ins.value != nil else { efbSuggestion = nil; return }
        let before = flightPlan
        // A staged MISSED APPROACH is not a plain direct-to: it lays in the whole published sequence and
        // drops the abandoned approach. Matched on the suggestion's own id so nothing else can trip it.
        if let m = pendingMissed, suggestion.id == "missed-\(m.airport)-\(m.ident)" {
            applyMissedApproach(m)
            NSLog("Obelisk: EFB accept kind=missedApproach before=[%@] after=[%@]",
                  Self.assignmentDigest(before), Self.assignmentDigest(flightPlan))
            Haptics.impact(.medium)
            efbSuggestion = nil
            return
        }
        var notLoaded: String?              // why a SID or STAR was not loaded, when it was not
        switch ins.kind {
        case .directTo:        directTo(ins.target)
        // `qualifier` is where the approach TYPE actually survives: ATCCommandParser.parseApproach sets
        // it to "ILS"/"RNAV"/"LDA"/…, whereas rawTranscript is empty for every clearance the app really
        // produces (EFBSuggestion.make → ATCInstruction(command:) defaults it, and the one initializer
        // that fills it has no production caller). Passing rawTranscript alone made the type-aware pick
        // silently inert — it fell straight back to first-by-ident, which is the bug it was fixing.
        case .clearedApproach: loadApproachForRunway(ins.target,
                                                     spoken: ins.qualifier + " " + ins.rawTranscript)
        case .loadSID:         notLoaded = loadProcedureByIdent(kind: "SID", ident: ins.target).problem(ins)
        case .loadStar:        notLoaded = loadProcedureByIdent(kind: "STAR", ident: ins.target).problem(ins)
        case .altitude:        setAssignedAltitude(ins.value)
        case .heading:         setAssignedHeading(ins.value)
        case .speed:           setAssignedSpeed(ins.value)
        case .squawk:          setAssignedSquawk(ins.target)
        case .frequencyChange: setActiveFrequency(ins.target, facility: ins.modifier)
        }
        // Reversible audit trail: log kind/value/confidence/callsign and the before→after assigned block.
        NSLog("Obelisk: EFB accept kind=%@ target=%@ conf=%@ callsign=%@ before=[%@] after=[%@]",
              ins.kind.rawValue, ins.target, ins.confidence.rawValue, ins.callsign,
              Self.assignmentDigest(before), Self.assignmentDigest(flightPlan))
        // A SID/STAR/approach accept silently NO-OPS when the named procedure/runway is not published at
        // the active field (loadProcedureByIdent / loadApproachForRunway just return). Firing the success
        // haptic and clearing the banner then teaches the pilot the procedure is loaded when the route is
        // unchanged — a confident lie about what the aircraft will fly. Tell them instead, with a
        // distinct "didn't take" cue. Test whether the target slot is actually POPULATED afterward, NOT
        // whether the plan changed: re-accepting an already-loaded procedure is a legitimate no-change
        // that must still read as loaded, not "isn't published".
        //
        // A SID or STAR that needs a transition is the exception: an earlier one can still be in the slot,
        // so the slot looks right although this accept loaded nothing. Its own result decides.
        if let notLoaded {
            detail = notLoaded
            Haptics.impact(.rigid)
        } else if ins.kind.loadsAProcedure, !isProcedureLoaded(kind: ins.kind, target: ins.target) {
            detail = ProcedureRowChoice.notPublishedText(ins)
            Haptics.impact(.rigid)
        } else {
            Haptics.impact(.medium)
        }
        efbSuggestion = nil
    }

    /// A compact "ALT/HDG/SPD/SQ/COM" digest of a plan's ATC-assigned values, for the accept audit log.
    private static func assignmentDigest(_ plan: FlightPlan?) -> String {
        guard let p = plan else { return "" }
        var bits: [String] = []
        if let a = p.assignedAltitudeFt { bits.append("ALT \(a)") }
        if let h = p.assignedHeadingDeg { bits.append("HDG \(h)") }
        if let s = p.assignedSpeedKt { bits.append("SPD \(s)") }
        if let sq = p.assignedSquawk { bits.append("SQ \(sq)") }
        if let f = p.activeFrequency { bits.append("COM \(f)") }
        return bits.joined(separator: ", ")
    }

    /// Discard the pending suggestion without acting (logged so rejected mis-parses are analyzable).
    func dismissEFBSuggestion() {
        if let ins = efbSuggestion?.instruction {
            NSLog("Obelisk: EFB dismiss kind=%@ target=%@ conf=%@", ins.kind.rawValue, ins.target, ins.confidence.rawValue)
        }
        efbSuggestion = nil
        pendingMissed = nil     // a declined go-around must not stay armed for the NEXT accept
    }

    // MARK: ForeFlight hand-off (offline URL scheme + .fpl share)

    /// Accept the pending suggestion AND hand the amended plan to ForeFlight (the chip's one-tap
    /// "Accept ➔ ForeFlight" action). The hand-off fires only when accepting actually CHANGED the
    /// plan — a SID/STAR/approach accept silently no-ops when no CIFP procedure matches at the
    /// active airport, and switching the pilot into ForeFlight then would misrepresent the
    /// clearance as loaded. Falls back to a plain accept when the integration is off.
    func acceptEFBSuggestionSendingToForeFlight() {
        guard efbSuggestion != nil else { return }                        // state check (rule 7)
        guard offersForeFlight else { acceptEFBSuggestion(); return }     // integration off → plain accept
        let before = flightPlan
        acceptEFBSuggestion()
        guard ForeFlightExport.shouldHandoff(before: before, after: flightPlan) else { return }
        // openInForeFlight can still decline (a changed plan can serialize to <2 tokens, e.g. a
        // direct-to with no departure filed). The accept — this button's primary job — already
        // happened; staying in-app is the correct quiet outcome for an unsendable route.
        openInForeFlight()
    }

    /// Open ForeFlight with the current filed plan on its Maps view (offline app-to-app URL scheme;
    /// no network involved). No-op when nothing is filed or the plan serializes to fewer than two
    /// route tokens — a single point is not worth switching apps for.
    func openInForeFlight() {
        guard let plan = flightPlan, !plan.isEmpty else { return }        // state check (rule 7)
        guard let url = ForeFlightExport.url(for: plan) else { return }
        UIApplication.shared.open(url)                                    // backgrounds Obelisk; capture
    }                                                                     // pauses/resumes via handleScenePhase

    // MARK: - Clearance Test Bench (buried diagnostic)
    //
    // Replays scripted ATC through the REAL detector so the ownship-clearance → amended-plan feature
    // can be exercised on the bench (no airplane, no live ATC). It edits flight state, so it runs
    // ONLY inside a snapshot/restore sandbox — see `FlightStateSnapshot` and `diagnosticBeginBench`.

    /// Enter the bench: snapshot the real flight state (+ crash breadcrumb), stop any live capture, and
    /// switch into a sandbox where the detector is on and ForeFlight auto-launch is off (the bench
    /// offers an explicit Send-to-ForeFlight instead). Idempotent.
    func diagnosticBeginBench() {
        guard !diagnosticActive else { return }
        if isRunning { stop() }                       // no live audio may drive the sandbox detector
        let snap = FlightStateSnapshot.capture()
        snap.persistAsBreadcrumb()                    // survives a kill → restored at next launch
        diagnosticSnapshot = snap
        diagnosticSavedDismissed = hazardDismissedIDs // preserve real hazard-banner dismissals
        diagnosticActive = true
        efbSuggestion = nil
        efbSuggestionsEnabled = true                  // the bench needs the detector running
        foreflightEnabled = false                     // accept must NOT auto-open ForeFlight here
        assert(diagnosticSnapshot != nil, "bench entered without a snapshot to restore from")
    }

    /// Leave the bench and restore the real flight state verbatim (in-memory snapshot, falling back to
    /// the persisted breadcrumb). Reassigning the mirrors re-persists + rewires for the real plan.
    func diagnosticEndBench() {
        guard diagnosticActive else { return }
        let snap = diagnosticSnapshot ?? FlightStateSnapshot.pending() ?? FlightStateSnapshot.capture()
        snap.restoreBlobs()
        FlightStateSnapshot.clearBreadcrumb()
        // Reassign while diagnosticActive is STILL true, so the plan didSet suppresses the sandbox
        // side effects (chart/plate downloads, hazard-dismissal reset) for the restore too.
        flightPlan = FlightPlan.load()
        aircraftProfiles = AircraftStore.load()
        airport = snap.airport
        efbSuggestionsEnabled = snap.efbSuggestionsEnabled
        foreflightEnabled = snap.foreflightEnabled
        efbGroundingCache = nil
        lastEFBRecordID = nil
        efbSuggestion = nil
        if let saved = diagnosticSavedDismissed { hazardDismissedIDs = saved }   // real dismissals back
        diagnosticSavedDismissed = nil
        diagnosticSnapshot = nil
        diagnosticActive = false
        refreshHazardAlert()   // reflect the restored real plan + dismissals
    }

    /// Run one scenario end-to-end (transcript-injection mode): install the sandbox plan/context,
    /// prime grounding, replay each scripted transmission through the real detector, then — for a
    /// positive scenario that staged the expected command — accept it and read back the amended plan.
    func diagnosticRunScenario(_ s: ClearanceScenario) -> ScenarioRunResult {
        assert(diagnosticActive, "run a scenario only inside the bench (restore depends on it)")
        assert(!s.script.isEmpty, "a scenario must have at least one transmission")
        flightPlan = s.seedPlan()
        airport = s.airport
        diagnosticPrimeGrounding()
        let (txResults, staged) = diagnosticReplay(s)
        return diagnosticEvaluate(s, transmissions: txResults, staged: staged)
    }

    /// Synchronously build + install the grounding cache for the current sandbox, so the FIRST
    /// injected clearance can fire (the live path deliberately skips the first post-change line).
    private func diagnosticPrimeGrounding() {
        guard let plan = flightPlan else { efbGroundingCache = nil; return }
        let ident = efbActiveIdent()
        let routeIdents = plan.fullRoute.prefix(256).map { $0.ident }
        let grounding = Self.buildEFBGrounding(ident: ident, routeIdents: routeIdents,
                                               endpointAirports: [plan.departure, plan.destination, plan.alternate])
        efbGroundingEpoch += 1                         // cancel any in-flight async refresh
        efbGroundingCache = (ident, plan, grounding)
        assert(efbGroundingCache != nil, "grounding prime produced no cache")
    }

    /// Feed each transmission through `interpretForEFB`, recording whether THIS line staged a
    /// suggestion (`efbSuggestion` is cleared before each line so a result reflects only that line).
    private func diagnosticReplay(_ s: ClearanceScenario) -> ([TransmissionResult], ATCCommand?) {
        lastEFBRecordID = nil
        efbSuggestion = nil
        var records: [TranscriptRecord] = []
        var out: [TransmissionResult] = []
        var staged: ATCCommand?
        let bound = min(s.script.count, 64)            // rule 2: statically bounded
        assert(bound >= 1, "replay needs at least one transmission")
        for i in 0..<bound {
            let tx = s.script[i]
            records.append(diagnosticMakeRecord(text: tx.text, role: tx.role))
            efbSuggestion = nil
            interpretForEFB(records)
            let fired = efbSuggestion
            // A line is correct when it fires iff it SHOULD: only a positive scenario's ownship
            // target should fire. A fail-safe target — even one addressed to us (a retraction) — must
            // stay silent, so drive the expectation from the category, not merely "addressed to me".
            let shouldFire = i == s.targetIndex && s.category.expectsSuggestion && tx.toOwnship
            let ok = (fired != nil) == shouldFire
            out.append(TransmissionResult(id: tx.id, text: tx.text, toOwnship: tx.toOwnship,
                firedSuggestion: fired != nil, commandKind: fired?.command?.kind.rawValue,
                commandTarget: fired?.command?.target, asExpected: ok))
            if i == s.targetIndex { staged = fired?.command }
        }
        efbSuggestion = nil
        return (out, staged)
    }

    /// Build a synthetic finished transcript line — the exact inputs `interpretForEFB` reads
    /// (`role`, `display`/`normalizedDisplay`), with the pipeline-timing fields zeroed.
    private func diagnosticMakeRecord(text: String, role: TurnRole) -> TranscriptRecord {
        assert(!text.isEmpty, "a scripted transmission needs text")
        var r = TranscriptRecord(text: text, streamStartS: 0, streamEndS: 0, audioDurationMs: 0,
            captureToTextMs: 0, transcribeMs: 0, realTimeFactor: 0, prompt: "", corrected: text,
            corrections: [], timestamp: "")
        r.role = role
        return r
    }

    /// Decide pass/fail and, for a positive scenario that staged the right command, accept it and
    /// verify the amended plan. Fail-safe scenarios pass iff nothing fired anywhere.
    private func diagnosticEvaluate(_ s: ClearanceScenario, transmissions: [TransmissionResult],
                                    staged: ATCCommand?) -> ScenarioRunResult {
        let noDecoyFired = !transmissions.enumerated()
            .contains { $0.offset != s.targetIndex && $0.element.firedSuggestion }
        if !s.category.expectsSuggestion {
            let clean = transmissions.allSatisfy { !$0.firedSuggestion }
            return ScenarioRunResult(scenarioID: s.id, title: s.title, passed: clean,
                summary: clean ? "Correctly ignored — no plan change was staged."
                               : "FAILED — a suggestion fired that never should have.",
                transmissions: transmissions, resultingPlanSummary: nil, didAmendPlan: false)
        }
        guard let cmd = staged, cmd.kind.rawValue == s.expected.commandKind,
              (s.expected.target == nil || cmd.target == s.expected.target), noDecoyFired else {
            return ScenarioRunResult(scenarioID: s.id, title: s.title, passed: false,
                summary: diagnosticFailSummary(s, staged: staged, noDecoyFired: noDecoyFired),
                transmissions: transmissions, resultingPlanSummary: nil, didAmendPlan: false)
        }
        efbSuggestion = EFBSuggestion.make(id: "diag-\(s.id)", command: cmd, source: s.target?.text ?? "")
        acceptEFBSuggestion()
        let planOK = diagnosticPlanMatches(s.expected)
        return ScenarioRunResult(scenarioID: s.id, title: s.title, passed: planOK,
            summary: planOK ? "Recognized, staged, and the plan amended as expected."
                            : "Right clearance staged, but the amended plan didn't match.",
            transmissions: transmissions, resultingPlanSummary: flightPlan.map(diagnosticPlanSummary),
            didAmendPlan: true)
    }

    /// Whether the amended plan matches the scenario's post-accept expectations.
    private func diagnosticPlanMatches(_ exp: ExpectedOutcome) -> Bool {
        guard let p = flightPlan else { return false }
        if let dest = exp.expectDestination, p.destination != dest { return false }
        if exp.expectRouteCleared, !p.route.isEmpty { return false }
        switch exp.expectProcedureKind {
        case "SID":  return p.departureProcedure != nil
        case "STAR": return p.arrivalProcedure != nil
        case "IAP":  return p.approachProcedure != nil
        default:     return true
        }
    }

    /// A compact human-readable line for the amended plan (shown in the result + the send-to-FF row).
    private func diagnosticPlanSummary(_ p: FlightPlan) -> String {
        var parts: [String] = []
        let ends = [p.departure, p.destination].filter { !$0.isEmpty }.joined(separator: " → ")
        if !ends.isEmpty { parts.append(ends) }
        if !p.route.isEmpty { parts.append("via " + p.route.joined(separator: " ")) }
        if let sid = p.departureProcedure { parts.append("SID " + sid.ident) }
        if let star = p.arrivalProcedure { parts.append("STAR " + star.ident) }
        if let iap = p.approachProcedure { parts.append("APP " + iap.ident) }
        return parts.isEmpty ? "empty plan" : parts.joined(separator: "  ·  ")
    }

    private func diagnosticFailSummary(_ s: ClearanceScenario, staged: ATCCommand?, noDecoyFired: Bool) -> String {
        if !noDecoyFired { return "FAILED — a transmission to another aircraft staged a change." }
        guard let cmd = staged else { return "FAILED — the clearance to you was not recognized." }
        return "FAILED — staged \(cmd.kind.rawValue) \(cmd.target); expected \(s.expected.commandKind ?? "none") \(s.expected.target ?? "")."
    }

    /// Write the resolved plan as a Garmin `.fpl` in the temp directory for the share sheet
    /// ("Copy to ForeFlight"), or nil when nothing is filed / nothing resolves. The export is the
    /// SENDABLE plan (approach slot + orphaned procedures dropped — see
    /// `ForeFlightExport.sendablePlan`). Resolution touches the nav DB + CIFP (SQLite), so it runs
    /// off-main (a cold nav DB parses a few MB — same detached pattern as `countLandabilityGap`).
    func writeFPLFile() async -> URL? {
        guard let plan = flightPlan, !plan.isEmpty else { return nil }    // state check (rule 7)
        let sendable = ForeFlightExport.sendablePlan(plan)
        let name = [plan.departure, plan.destination].filter { !$0.isEmpty }.joined(separator: " ")
        let url: URL? = await Task.detached(priority: .utility) {
            _ = NavDatabase.count                                         // warm the nav DB off-main
            let legs = ProcedureRoute.resolve(sendable)
            let xml = ForeFlightExport.fplXML(for: legs, routeName: name.isEmpty ? "Obelisk Route" : name)
            guard !xml.isEmpty else { return nil }                        // unresolvable plan → no file
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("Obelisk Route.fpl")
            do { try xml.write(to: dest, atomically: true, encoding: .utf8) } catch { return nil }
            return dest
        }.value
        guard !Task.isCancelled else { return nil }   // a newer plan superseded this build (.task id changed)
        return url
    }

    /// Load the coded approach for `runway` at the active airport into the flight plan (EFB "cleared for
    /// the approach"). Bounded lookup (rule 2).
    ///
    /// `spoken` is the controller's own words, and they are what separates the several approaches that
    /// share a runway. Matching on the runway designator alone took the first candidate in ident order,
    /// so at KMDW runway 04R (idents H04RY < I04R < L04R < R04RZ) "cleared for the ILS runway 4 right"
    /// loaded H04RY — an RNP AR approach requiring special authorization — in place of the ILS. The
    /// approach-type score is the same one the plate matcher uses, so both routes into the same
    /// decision agree.
    private func loadApproachForRunway(_ runway: String, spoken: String = "") {
        guard !runway.isEmpty else { return }
        let ident = liveContext?.airportIdent ?? (airport.isEmpty ? "" : airport)
        guard !ident.isEmpty else { return }
        let want = SlotSnap.parseDesignator(runway)
        guard !want.num.isEmpty else { return }
        var onRunway: [CIFPProcedure] = []
        for proc in CIFP.procedures(airport: ident).prefix(2048) where proc.kind == "IAP" {
            let have = SlotSnap.parseDesignator(proc.runway)
            if have.num == want.num, have.suffix == want.suffix { onRunway.append(proc) }
        }
        guard !onRunway.isEmpty else { return }
        let ranked = ApproachActivation.matchPlate(
            plateName: spoken, runway: nil,
            candidates: onRunway.map { (ident: $0.ident, name: $0.name, runway: $0.runway) })
        let pick = ranked.first.flatMap { r in onRunway.first { $0.ident == r.ident } } ?? onRunway[0]
        loadProcedure(pick)
        // ATC cleared us for THIS approach, so the strip and the armed MISSED button must track it.
        // Previously loadProcedure updated only the flight plan, leaving activeApproach pointing at a
        // DIFFERENT, hand-activated approach — so a go-around would have flown the wrong runway's
        // published missed. A "cleared for the approach" with no named transition is a vectors-to-final
        // join. (loadProcedure's flightPlan mutation already cleared the stale activeApproach via the
        // approachProcedure invariant; this sets the correct one.)
        // The published missed AND the published holds come from the one shared read, so a
        // clearance heard over the radio arms exactly what hand-activating the same approach would.
        // Until this was wired, an ATC-cleared approach carried no holds at all — the racetrack was
        // never drawn and the entry was never stated, on the path a pilot is most likely to use.
        let proper = approachProperContent(airport: pick.airport, ident: pick.ident)
        // "Cleared for the approach" with no named transition is a VECTORS join, filtered through the
        // same rule activateApproach uses. In practice the course reversal is published on TRANSITION
        // rows only, so this row yields the missed-approach hold; the filter keeps the two paths
        // structurally identical rather than relying on that.
        activeApproach = ActiveApproach(airport: pick.airport, ident: pick.ident, name: pick.name,
                                        runway: pick.runway, entry: .vectors,
                                        missedFixes: proper.missedFixes,
                                        holds: ApproachHolds.applicable(proper.holds, joinIsVectors: true))
        NSLog("Obelisk: approach CLEARED-loaded %@ %@ missed=%d holds=%d", pick.airport, pick.ident,
              activeApproach?.missedFixes.count ?? 0, activeApproach?.holds.count ?? 0)
    }

    /// Everything the approach-proper row contributes to an `ActiveApproach`: its legs, which of them
    /// are the missed approach, the published go-around sequence, and the published holds.
    ///
    /// THE SINGLE SOURCE OF TRUTH for both paths that can activate an approach — `activateApproach`
    /// (the pilot hand-activates) and `loadApproachForRunway` (ATC clears one over the air). The row is
    /// read ONCE and `splitMissed` runs ONCE here, and the holds are resolved from that same split,
    /// because a hold classified into a different segment than the legs around it would be presented as
    /// the wrong kind of hold — a course reversal offered as skippable when it is really the published
    /// end of a go-around, or vice versa. Two call sites deriving it separately is exactly how those
    /// disagree, and the ATC-cleared path previously resolved no holds at all.
    ///
    /// `arrivingFrom` is the aircraft's present position, and `MagneticVariation.at` supplies the local
    /// declination: published hold courses are MAGNETIC while a great-circle arrival track is TRUE, so
    /// the entry cannot be named without it (the resolver yields a nil entry rather than guessing).
    private func approachProperContent(airport: String, ident: String)
        -> (legs: [CIFPLeg], missedSeqs: Set<Int>, missedFixes: [String], holds: [ApproachHold]) {
        guard let proper = CIFP.approachProper(airport: airport, ident: ident) else {
            return ([], [], [], [])
        }
        let legs = Array(CIFP.legs(procedureID: proper.id).prefix(256))      // statically bounded
        let split = ApproachActivation.splitMissed(
            legs.map { (seq: $0.seq, fix: $0.fix, legType: $0.legType) }, roles: legs.map(\.role))
        let missedSeqs = Set(split.missed)
        var missedRaw: [String] = []
        for leg in legs where missedSeqs.contains(leg.seq) { missedRaw.append(leg.fix) }
        let holds = ApproachHolds.resolve(legs: legs, missedSeqs: missedSeqs,
                                          arrivingFrom: presentPosition,
                                          variation: MagneticVariation.at,
                                          field: AirportCoordinates.coordinate(icao: airport),
                                          runways: CIFP.runways(airport: airport))
        return (legs, missedSeqs, ApproachActivation.missedSequence(missedRaw), holds)
    }

    // MARK: Loaded procedures (Phase 5 — SID / STAR / approach into the active flight plan)

    /// Load a coded procedure into the flight plan so its legs draw as the active route and its fixes
    /// ground the corrector. Captures the fix idents now (bounded, deduped). Validates the input (rule 7).
    func loadProcedure(_ proc: CIFPProcedure) {
        guard !proc.ident.isEmpty, !proc.airport.isEmpty else { return }
        var fixes: [String] = []
        var seen = Set<String>()
        for leg in CIFP.legs(procedureID: proc.id).prefix(256) {   // statically bounded
            let f = leg.fix.uppercased()
            if !f.isEmpty, !CIFP.isRunwayPseudoFix(f), seen.insert(f).inserted { fixes.append(f) }
        }
        let loaded = LoadedProcedure(airport: proc.airport, kind: proc.kind, ident: proc.ident,
                                     name: proc.name, runway: proc.runway, transition: proc.transition, fixes: fixes)
        editPlan { $0.loadProcedure(loaded) }
        previewedProcedure = nil          // it's part of the route now, not just a preview
    }

    // MARK: Active approach (activate → fly it → missed)

    /// Whether the app WINDOW is compact-width, recorded by the console.
    ///
    /// ⚠️ Not the same as reading `\.horizontalSizeClass` wherever you happen to be. A presented
    /// sheet has its own compact environment on an iPad, so a control inside one that asks the
    /// environment gets "compact" for a regular-width app and takes the phone path — which is how
    /// the demo screen armed the emergency into a modal NRST sheet instead of the docked panel.
    @Published var isCompactWindow = false

    /// The off-field glide the pilot has armed after rehearsing it, if any.
    ///
    /// ⚠️ DELIBERATELY NOT AN `ActiveApproach`. That type is CIFP-shaped — airport, ARINC ident,
    /// runway, published holds, coded missed segment — and expressing a glide to unsurveyed ground
    /// in it would have required inventing an airport, an ident and a runway for a field nobody has
    /// ever landed on. The whole design of this layer has been to avoid borrowing that authority, so
    /// the two stay separate types and the map draws them differently.
    ///
    /// Transient, like an active approach: this is a phase of THIS flight and never persists.
    @Published var armedGlidePlan: LZGlidePlan?

    /// The approach the pilot has ACTIVATED, and how they are joining it. Distinct from a merely
    /// *loaded* procedure: this is the one being flown, it is what arms the missed-approach control,
    /// and it is what the map draws as the active approach path. Transient by design — an approach is
    /// a phase of THIS flight, so it is not persisted across launches.
    @Published var activeApproach: ActiveApproach? {
        didSet {
            guard didFinishInit, activeApproach?.id != oldValue?.id else { return }
            // Every path that ends an approach runs through here (cancel, go-around applied, the plan
            // reconcile), so the entry options are dropped in ONE place rather than at each call site.
            if activeApproach == nil { approachEntryOptions = [] }
            rebuildApproachProfile()
        }
    }

    /// Activate an approach: amend the route to join it at `entry`, load its legs, and arm the missed.
    ///
    /// The route amendment is deliberately NOT `FlightPlan.directTo`, which clears the route and makes
    /// the target the DESTINATION — wrong here, because the IAF is a point on the way to the airport,
    /// not the airport. Instead the IAF is appended as the last enroute waypoint so the plan still ends
    /// at the field, and the coded approach legs are loaded on top.
    ///
    /// For `.vectors` there is no IAF to fly to: ATC will vector to final, so the route is left alone
    /// and only the approach itself is loaded.
    func activateApproach(_ proc: CIFPProcedure, entry: ApproachActivation.Entry) {
        guard !proc.ident.isEmpty, !proc.airport.isEmpty else { return }   // rule 7
        assert(proc.kind == "IAP", "activateApproach given a non-approach")
        // Activating is the OTHER way an active approach is replaced, and it must disarm the outgoing
        // approach's missed exactly as cancelling does. Otherwise the chip for approach A stayed on
        // screen and stayed acceptable after activating B, and accepting it laid in A's missed — which
        // ends by clearing the loaded approach, so it silently dropped the approach just activated.
        disarmMissedApproach()
        dismissedConstraintFix = nil           // a new approach is a new set of crossings to watch

        // Legs: the chosen transition first (how we get in), then the approach proper (final + missed).
        var fixes: [String] = []
        var seen = Set<String>()
        var missedFixes: [String] = []
        var holds: [ApproachHold] = []
        if case .transition(let t) = entry {
            let tLegs = Array(CIFP.legs(airport: proc.airport, ident: proc.ident, transition: t).prefix(256))
            for leg in tLegs {
                let f = leg.fix.uppercased()
                if !f.isEmpty, !CIFP.isRunwayPseudoFix(f), seen.insert(f).inserted { fixes.append(f) }
            }
            // ⚠️ THE HOLD IN LIEU OF PROCEDURE TURN LIVES HERE, NOT IN THE APPROACH-PROPER ROW.
            // Measured over cycle 2607: all 6,689 HF legs sit in TRANSITION rows and exactly ZERO in
            // the row with transition="". Resolving holds only from the approach proper therefore found
            // the missed-approach hold and never once found the course reversal — the skip control could
            // not appear. Transition legs are never part of the missed approach, so no missed sequences.
            holds += ApproachHolds.resolve(legs: tLegs, missedSeqs: [], arrivingFrom: presentPosition,
                                           variation: MagneticVariation.at,
                                           field: AirportCoordinates.coordinate(icao: proc.airport))
        }
        // ONE read of the approach-proper row, shared with the ATC-cleared path: its legs, its missed
        // split, the go-around sequence and the published holds all come from the same call, so the
        // two paths cannot classify the same leg differently. (This row was previously read twice —
        // once here and again inside the missed-fixes helper — and split twice with it.)
        let proper = approachProperContent(airport: proc.airport, ident: proc.ident)
        holds += proper.holds
        for leg in proper.legs where !proper.missedSeqs.contains(leg.seq) {
            let f = leg.fix.uppercased()
            guard !f.isEmpty, !CIFP.isRunwayPseudoFix(f) else { continue }
            if seen.insert(f).inserted { fixes.append(f) }
        }
        missedFixes = proper.missedFixes

        let loaded = LoadedProcedure(airport: proc.airport, kind: proc.kind, ident: proc.ident,
                                     name: proc.name, runway: proc.runway,
                                     transition: entry.iafFix ?? "", fixes: fixes)
        editPlan { plan in
            plan.joinApproach(at: entry.iafFix, airport: proc.airport, from: presentPosition)
            plan.loadProcedure(loaded)
        }
        // Which holds apply is decided by the shared filter, not re-expressed here — the ATC-cleared
        // path applies the identical rule.
        let joinIsVectors = entry.iafFix == nil
        let applicable = ApproachHolds.applicable(holds, joinIsVectors: joinIsVectors)
        activeApproach = ActiveApproach(airport: proc.airport, ident: proc.ident, name: proc.name,
                                        runway: proc.runway, entry: entry, missedFixes: missedFixes,
                                        holds: applicable)
        // Read the OTHER ways onto this approach once, here, so the in-flight chooser is a published
        // property rather than a database round trip inside a view body. `ConsoleView` re-evaluates many
        // times a second in a live session (it observes inputLevel, gpsFix and records), and a Menu's
        // content is built with its enclosing body — the same trap this file already documents for
        // `approachProfile` and PlatesTabView documents for its binder rows.
        approachEntryOptions = CIFP.entryOptions(airport: proc.airport, ident: proc.ident)
        // READ THE CHART. Whether this approach is flown to a decision altitude or levelled at an MDA is
        // printed in the plate's minima block and is not derivable from the coded data, so the profile
        // falls back to a conservative reading of the TITLE until the plate has been parsed. Kick that
        // parse off now, for THIS approach's plate only.
        //
        // Costs nothing a pilot would notice and — deliberately — downloads nothing. `MinimaStore.ensure`
        // refuses unless the PDF is already on disk, which it usually is: `autoPackFlightBag` defaults on
        // and PlateBag has already pulled every chart for the filed route's airports. Measured, the parse
        // is ~50 ms on a Mac and runs detached at userInitiated, and roughly 7 approaches in 10 yield a
        // readable minima block; the rest correctly stay on the conservative fallback.
        ensureMinimaForActiveApproach()
        previewedProcedure = nil
        Haptics.impact(.medium)
        NSLog("Obelisk: approach ACTIVATED %@ %@ entry=%@ legs=%d missed=%d",
              proc.airport, proc.ident, entry.label, fixes.count, missedFixes.count)
    }

    /// Every published way onto the ACTIVE approach, read once at activation. Empty when none is active.
    ///
    /// Held rather than queried on demand for the reason stated at `activateApproach`: this is a
    /// database read and the only place it would otherwise be called from is a view body.
    @Published private(set) var approachEntryOptions: [ApproachEntryOption] = []

    /// Re-join the ACTIVE approach at a different published transition — or switch to vectors.
    ///
    /// Being re-cleared onto a different feeder is ordinary, not exotic, and until now it cost the pilot
    /// a plate hunt with the map covered: the only routes to the entry chooser were gated behind a
    /// matching plate row, and the active-approach strip offered no way back to it at all. Re-calling
    /// `activateApproach` with a new entry is already the correct write path end to end — the route, the
    /// legs, the holds and the vertical profile all rebuild from it — so this is about making that
    /// reachable, plus the three things a naive re-activation would silently discard.
    ///
    /// 1. THE STALE IAF. `joinApproach(at: nil)` deliberately leaves the enroute route alone, because a
    ///    vectors join has no fix to fly to. But a transition join set `route` to exactly `[thatIAF]`,
    ///    so switching transition→vectors would have left the aircraft routed direct to the feeder it is
    ///    no longer using. Cleared here, and ONLY when the route is still exactly that one fix — a route
    ///    the pilot has since edited is theirs, not ours to discard.
    /// 2. THE STAGED GO-AROUND. The missed sequence comes from the approach-PROPER row and does not vary
    ///    with the transition, so withdrawing an armed missed because the pilot re-picked a feeder would
    ///    be a regression. Carried across.
    /// 3. SKIPPED HOLDS. Carried as an INTERSECTION: a skip only means anything for a hold that still
    ///    exists, and the new transition may publish an entirely different course reversal (or none).
    func changeApproachEntry(to entry: ApproachActivation.Entry) {
        guard let current = activeApproach else { return }                    // rule 7
        guard current.entry != entry else { return }                          // nothing to do
        guard let proc = CIFP.approachProper(airport: current.airport, ident: current.ident) else {
            // The coded row is gone — an AIRAC swap under a live approach. Re-activating from a
            // synthesized record would load legs we cannot verify, so say so and change nothing.
            detail = "\(current.ident) is no longer in the current CIFP cycle — reactivate the approach."
            return
        }
        let staged = pendingMissed
        let stagedSuggestion = efbSuggestion?.id == staged.map { "missed-\($0.airport)-\($0.ident)" }
            ? efbSuggestion : nil
        let skipped = current.skippedHoldIDs
        if entry.iafFix == nil, let leavingIAF = current.entry.iafFix {
            editPlan { plan in
                if plan.route.count == 1,
                   plan.route[0].caseInsensitiveCompare(leavingIAF) == .orderedSame { plan.route = [] }
            }
        }
        activateApproach(proc, entry: entry)
        guard var rejoined = activeApproach else { return }
        rejoined.skippedHoldIDs = skipped.intersection(Set(rejoined.holds.map(\.id)))
        activeApproach = rejoined
        if staged != nil {
            pendingMissed = rejoined            // same missed sequence, now carrying the new entry
            if let s = stagedSuggestion { efbSuggestion = s }
        }
        NSLog("Obelisk: approach ENTRY CHANGED %@ %@ %@ -> %@ (holds kept skipped=%d)",
              current.airport, current.ident, current.entry.label, entry.label,
              rejoined.skippedHoldIDs.count)
    }

    // MARK: - Approach vertical profile

    /// The side-on profile of the active approach's final segment, rebuilt when the approach changes.
    ///
    /// Held rather than recomputed per render: it reads the CIFP legs and the runway record, which is a
    /// database round trip that has no business running inside a view body several times a second.
    @Published private(set) var approachProfile: ApproachProfile?

    /// Terrain under that final segment, sampled once with the approach. Same reason, and the same
    /// surface-model caveats as the AGL readout apply — it is situational awareness, not an obstacle
    /// database, which is exactly why the profile draws it as ground rather than as a clearance line.
    @Published private(set) var approachProfileTerrain: [ApproachTerrainSample] = []

    /// Rebuild the profile for the active approach (or clear it). Called from the `activeApproach` didSet
    /// so the profile and the approach can never describe different procedures.
    func rebuildApproachProfile() {
        guard let appr = activeApproach else {
            approachProfile = nil; approachProfileTerrain = []; return
        }
        let content = approachProperContent(airport: appr.airport, ident: appr.ident)
        let finalLegs = content.legs.filter { !content.missedSeqs.contains($0.seq) }
        // Anchor on the LANDING THRESHOLD, not the airport reference point: the geometry hangs off the
        // threshold crossing height, and an ARP can sit a mile from the touchdown zone.
        // ⚠️ `hasSuffix("")` is TRUE for every string, and a CIRCLING or point-in-space approach codes an
        // EMPTY runway — so this matched the first runway record in the table and anchored the whole
        // profile (its distance axis AND its crossing altitude) on an arbitrary runway end the procedure
        // has nothing to do with. There is no landing threshold to measure to on those procedures, and
        // saying so is the correct answer.
        let rwy = Self.landingThreshold(airport: appr.airport, runway: appr.runway)
        // Threshold elevation: the terrain grid under the runway threshold itself. The airport table's
        // field elevation is the ARP's, which can differ from the touchdown zone by tens of feet, and the
        // whole geometry hangs off the threshold. Nil is fine — the profile then anchors on the runway
        // leg's own published crossing altitude, which already includes it.
        let elev = rwy.map { TerrainElevation.shared.elevationFt(at: $0.coord) } ?? nil
        // THE CHART IS THE AUTHORITY, when we have read it. Whether an approach is flown to a decision
        // altitude or levelled at an MDA is printed in the plate's minima block and is NOT derivable from
        // the coded data — "RNAV (GPS) RWY 17" is the title either way. When MinimaStore has already
        // parsed this plate, believe it; otherwise `build` falls back to the conservative name test.
        let profile = ApproachProfile.build(legs: finalLegs, threshold: rwy?.coord,
                                            thresholdElevFt: elev, airport: appr.airport,
                                            approachName: appr.name, codedRunway: appr.runway,
                                            publishedVerticalGuidance: chartVerticalGuidance(for: appr))
        approachProfile = profile.isDrawable ? profile : nil
        rebuildApproachBrief()
        approachProfileTerrain = profile.isDrawable
            ? Self.sampleApproachTerrain(profile: profile, threshold: rwy?.coord) : []
    }

    /// ITEM 18 — RESET. Put the map back to its ordinary state and re-centre.
    ///
    /// ⚠️ SCOPED, AND THE SCOPE IS THE POINT. It clears the DECLUTTER MASK and re-centres on the
    /// aircraft. It deliberately does NOT "restore defaults" for the nine layer toggles, because those
    /// defaults are not the pilot's set — airspace/nearby/airways/TFRs default ON while
    /// radar/wind/smoke/hazards/traffic default OFF — so a blanket restore would silently invert a
    /// pilot flying with winds aloft up and airways down. Nor does it touch the ACTIVE APPROACH or its
    /// transition: changing that re-routes the aircraft, and a control labelled "Reset" must never do
    /// that. Reset undoes what Declutter did; it does not undo the flight.
    func resetMapView() {
        declutter = false
        mapFocus = nil
        searchHighlight = nil
        sendMapCommand(.centerOwnship)
        Haptics.impact(.light)
    }

    /// ITEM 34 — the frequencies for the ACTIVE approach's field, in the order they are used.
    ///
    /// ⚠️ NOT per-PROCEDURE, and the UI must not imply it is. Measured: 1,628 of the 1,679 airports with
    /// an approach frequency publish MORE THAN ONE (max 19 at one field), 74 of 5,098 approach rows name
    /// a runway, and matching a sectorized approach frequency to an actual IAP runway end succeeds for
    /// 51 of 6,300 ends — 0.8%. So this is the FIELD's list, with each entry's published sectorization
    /// shown so the pilot can pick, rather than one silently chosen on their behalf.
    var approachComs: [(label: String, value: String, note: String)] {
        guard let appr = activeApproach else { return [] }
        let tiers: [(match: String, label: String)] = [
            ("ATIS", "ATIS"), ("D-ATIS", "ATIS"), ("APCH", "APCH"),
            ("LCL", "TWR"), ("CTAF", "CTAF"), ("UNIC", "UNICOM"), ("GND", "GND"),
        ]
        var out: [(String, String, String)] = []
        var seen = Set<String>()
        let freqs = AirportData.frequencies(airport: appr.airport).prefix(256)   // bounded (rule 2)
        for tier in tiers {                                                      // bounded (rule 2)
            for f in freqs where f.use.uppercased().hasPrefix(tier.match) {
                let key = tier.label + f.value
                guard seen.insert(key).inserted, out.count < 12 else { continue }
                out.append((tier.label, f.value,
                            f.sectorization.trimmingCharacters(in: .whitespaces)))
            }
        }
        assert(out.count <= 12, "approachComs: over the display cap")
        return out
    }

    /// The approach brief for the ACTIVE approach — assembled once when it is activated and when its
    /// plate finishes parsing, never per render. Nil when no approach is active.
    @Published private(set) var approachBrief: ApproachBrief?

    /// Build the brief from what is already on the device. All reads are local; nothing is fetched.
    /// The published Baro-VNAV low-temperature limit for the approach being flown, °C.
    ///
    /// Item 32's positioning annotation: an LNAV/VNAV line is NOT AUTHORISED below this temperature, and
    /// the limitation begins at the final approach fix — which is a station on the profile, so it can be
    /// drawn where it applies rather than stated as a footnote. Nil whenever the plate does not publish
    /// a limit, which is most of them; the annotation then draws nothing at all.
    func activeBaroVNAVLimitC() -> Double? {
        guard let appr = activeApproach else { return nil }
        for chart in Procedures.forAirport(appr.airport).prefix(64)          // bounded (rule 2)
        where chart.category == .approach {
            guard !ApproachActivation.matchPlate(plateName: chart.name, runway: appr.runway,
                                                 candidates: [(ident: appr.ident, name: appr.name,
                                                               runway: appr.runway)]).isEmpty,
                  let m = minima.result(for: chart)?.minima else { continue }
            // ⚠️ `continue`, NOT `return nil`. Several charts can match the flown approach (an ILS plate
            // and its RNAV sibling both name the runway), and bailing on the first one that publishes no
            // limit hid the annotation for approaches that do publish one.
            guard let limit = MinimaSolver.temperatureLimit(m), let lo = limit.minC else { continue }
            assert(lo > -100 && lo < 60, "activeBaroVNAVLimitC: implausible limit")
            return Double(lo)
        }
        return nil
    }

    private func rebuildApproachBrief() {
        guard let appr = activeApproach else { approachBrief = nil; return }
        let ends = AirportData.runwayEnds(airport: appr.airport)
        let end = ends.first { $0.end.caseInsensitiveCompare(appr.runway) == .orderedSame }
        let rwy = AirportData.runways(airport: appr.airport)
            .first { $0.designator.uppercased().split(separator: "/").contains(where: {
                $0.compare(appr.runway, options: .caseInsensitive) == .orderedSame }) }
        // The published minimum, but ONLY from the row this approach is actually flown to — the same
        // rule chartVerticalGuidance uses, and for the same reason: a shared ILS/LOC plate carries both.
        var minimum: ApproachBrief.Minimum?
        for chart in Procedures.forAirport(appr.airport).prefix(64)          // bounded (rule 2)
        where chart.category == .approach {
            guard !ApproachActivation.matchPlate(plateName: chart.name, runway: appr.runway,
                                                 candidates: [(ident: appr.ident, name: appr.name,
                                                               runway: appr.runway)]).isEmpty,
                  let read = minima.result(for: chart), let m = read.minima else { continue }
            // The LOWEST category the chart publishes, named — not an assumed one. A pilot whose
            // aircraft is a higher category sees which figure they are looking at and can open the
            // Minima panel, which is still the authority.
            // The line's own label goes with it, so its RNP value and any * or # stay beside the figure.
            if let (cat, line) = MinimaSolver.briefLine(m, applies: { Self.minimaKindApplies($0, toApproachNamed: appr.name) }),
               let alt = line.altitudeFtMSL {
                let higher = MinimaSolver.mayBeHigher(line, category: cat, in: read)
                minimum = ApproachBrief.Minimum(category: cat, altitudeFtMSL: alt,
                                                isDecisionAltitude: line.usesDecisionAltitude,
                                                lineLabel: line.label + (higher ? " (\(MinimaSolver.mayBeHigherText))" : ""))
            }
            break
        }
        approachBrief = ApproachBrief(
            inboundCourseMag: nil,        // see ApproachProfile — published on only 40% of rows

            minimum: minimum,
            runway: appr.runway,
            runwayLengthFt: rwy?.lengthFt,
            touchdownZoneElevFt: end?.touchdownZoneElevationFt,
            approachLights: end?.approachLights ?? "",
            vgsi: end?.vgsi ?? "",
            edgeLights: rwy?.lights ?? "",
            vgsiAngleDeg: end?.visualGlidePathAngleDeg)
    }

    /// Parse the ACTIVE approach's own plate, from disk, so the vertical-guidance question is answered
    /// from the chart rather than from its title. One plate, never a fan-out over the airport.
    ///
    /// Does nothing while the plate is not on disk, so it is called again whenever one may have landed;
    /// `observePlates` picks up the finished parse.
    private func ensureMinimaForActiveApproach() {
        guard let appr = activeApproach, let chart = Self.plate(for: appr),
              minima.result(for: chart) == nil else { return }
        minima.ensure(chart, airport: appr.airport)
    }

    /// The first published plate that names the approach being flown.
    static func plate(for appr: ActiveApproach) -> AirportProcedure? {
        let want = [(ident: appr.ident, name: appr.name, runway: appr.runway)]
        return Procedures.forAirport(appr.airport).prefix(64).first {    // bounded (rule 2)
            $0.category == .approach
                && !ApproachActivation.matchPlate(plateName: $0.name, runway: appr.runway,
                                                  candidates: want).isEmpty
        }
    }

    /// The active approach's profile and brief read its plate, which can arrive long after activation.
    /// Watch both halves: a plate landing on disk, and its parse finishing. Each hops to the next
    /// main-actor turn because @Published fires before the value is set.
    private func observePlates() {
        plateBag.$job.dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.ensureMinimaForActiveApproach()
                }
            }
            .store(in: &plateCancellables)
        minima.$results
            .sink { [weak self] new in
                guard let self, let appr = self.activeApproach, let chart = Self.plate(for: appr),
                      new[MinimaStore.key(chart)] != nil, self.minima.result(for: chart) == nil else { return }
                Task { @MainActor in
                    guard self.activeApproach?.id == appr.id else { return }
                    self.rebuildApproachProfile()
                }
            }
            .store(in: &plateCancellables)
    }

    /// Is this minima row the one the named approach is actually flown to?
    ///
    /// The plate is shared; the procedure is not. A localizer approach reads the LOC line, not the ILS
    /// line printed above it on the same chart. Deliberately CONSERVATIVE about what it claims: the
    /// circling and sidestep lines are never the straight-in answer, and an unrecognised name matches
    /// nothing, which leaves the caller at nil and the conservative title test — not a guess.
    nonisolated static func minimaKindApplies(_ kind: PlateMinima.Kind,
                                              toApproachNamed name: String) -> Bool {
        let n = name.uppercased()
        switch kind {
        case .circling, .sidestep, .other:
            return false                                   // never the straight-in line
        case .ils, .gls:
            return n.contains("ILS") || n.contains("GLS") || n.contains("JPALS")
        case .localizer:
            return n.contains("LOC") || n.contains("LDA") || n.contains("SDF")
        case .ldaGS:
            return false                                   // the name does not say the glideslope is used
        case .lpv, .baroVNAV, .lnav, .lp, .gps:
            return n.contains("RNAV") || n.contains("GPS")
        case .rnpAR:
            return n.contains("RNP")
        case .vor:
            return n.contains("VOR")
        case .ndb:
            return n.contains("NDB")
        }
    }

    /// Does the PLATE publish a line flown to a decision altitude? nil when the plate has not been
    /// parsed, which is the common case — `MinimaStore` never downloads, so this is real evidence when
    /// it exists and silence when it does not.
    ///
    /// Read from the highest line the chart actually prints: an LPV, LNAV/VNAV, ILS, GLS or RNP AR line
    /// means a DA, and a chart whose best line is an LNAV, LOC, VOR or circling MDA means a level-off.
    /// That is the distinction 1,335 approaches were getting wrong from their title alone.
    private func chartVerticalGuidance(for appr: ActiveApproach) -> Bool? {
        // Reuse the app's own plate<->approach scorer, in the direction it is written: ask, for each
        // approach chart at the field, whether it matches THIS approach. That keeps the ILS-vs-LOC and
        // Y/Z-suffix rules in one place rather than re-deriving them here.
        let want = [(ident: appr.ident, name: appr.name, runway: appr.runway)]
        for chart in Procedures.forAirport(appr.airport).prefix(64)      // bounded (rule 2)
        where chart.category == .approach {
            guard !ApproachActivation.matchPlate(plateName: chart.name, runway: appr.runway,
                                                 candidates: want).isEmpty,
                  let m = minima.result(for: chart)?.minima else { continue }
            // ⚠️ ONLY THE ROWS THIS APPROACH IS FLOWN TO. A combined "ILS OR LOC RWY 06" plate carries
            // BOTH an S-ILS decision altitude AND an S-LOC minimum descent altitude, and matchPlate
            // pairs the LOC-ONLY coded procedure with that same plate — correctly, it is the right
            // chart. Asking "does ANY row use a DA" therefore answers about the ILS when the pilot is
            // flying the localizer: measured, 1,259 LOC-only approaches match a plate and 1,101 of them
            // (87.5%) would have reported a decision altitude on an approach with no glideslope. That
            // is the exact error ApproachProfile exists to avoid, and it is the one direction its
            // comments forbid.
            let mine = m.rows.filter { Self.minimaKindApplies($0.kind, toApproachNamed: appr.name) }
            guard !mine.isEmpty else { continue }
            return mine.contains { $0.kind.usesDecisionAltitude }
        }
        return nil
    }

    // MARK: simulated flight (developer diagnostics)

    /// Live configuration for the flight simulator. IN MEMORY ONLY — deliberately no UserDefaults key
    /// anywhere in this feature, so a simulation cannot survive a relaunch and greet a pilot as a real
    /// position.
    @Published var simConfig = ApproachSimulator.Config()
    @Published private(set) var simSpeedMultiplier: Double = 1
    @Published private(set) var simPaused = false

    /// Why the simulator will not arm. Each case names the specific thing that must change.
    enum SimRefusal: String, Equatable {
        case diagnosticsOff = "Developer diagnostics are not unlocked."
        case noApproach = "No approach is active — activate one first."
        case notFlyable = "This procedure has no threshold or final course to fly."
        case stratuxConnected = "A Stratux is supplying a real position. Disconnect it first."
        case moving = "The aircraft is moving. The simulator will not arm above 5 knots."
        case recording = "A flight is being recorded. Stop the recorder first."
    }

    /// Everything that must hold before a fake position may be published. The bar is deliberately
    /// "could this possibly be a real airplane?", not "is a real fix present" — a pilot at a desk has a
    /// perfectly good fix and must still be able to test, while an aircraft taxiing must be refused.
    func simulatorRefusal() -> SimRefusal? {
        if !diagnosticsEnabled { return .diagnosticsOff }
        guard let profile = approachProfile else { return .noApproach }
        if trustedStratuxOwnship != nil { return .stratuxConnected }
        if flightRecorder.isRecording { return .recording }
        if isAircraftMoving { return .moving }
        let threshold = activeApproach.flatMap { Self.landingThreshold(airport: $0.airport, runway: $0.runway) }
        guard ApproachSimulator(profile: profile, threshold: threshold?.coord) != nil else { return .notFlyable }
        return nil
    }

    /// Arm the simulator. Returns the refusal when it will not arm, nil when it did.
    @discardableResult
    func armSimulator() -> SimRefusal? {
        if let refusal = simulatorRefusal() { return refusal }
        guard let profile = approachProfile,
              let appr = activeApproach,
              let threshold = Self.landingThreshold(airport: appr.airport, runway: appr.runway) else {
            return .notFlyable
        }
        var config = simConfig
        config.startAtNm = ApproachSimulator.defaultStartNm(profile: profile)
        guard let sim = ApproachSimulator(profile: profile, threshold: threshold.coord, config: config) else {
            return .notFlyable
        }
        simConfig = config
        simPaused = false
        deviceLocation.startSimulation(sim, speedMultiplier: simSpeedMultiplier)
        return nil
    }

    func disarmSimulator() {
        deviceLocation.stopSimulation()
        simPaused = false
    }

    func setSimulatorPaused(_ paused: Bool) {
        simPaused = paused
        deviceLocation.setSimulation(paused: paused)
    }

    func setSimulatorSpeed(_ multiplier: Double) {
        simSpeedMultiplier = min(max(multiplier, 1), 20)
        deviceLocation.setSimulation(speedMultiplier: simSpeedMultiplier)
    }

    func applySimulatorConfig() {
        deviceLocation.updateSimulation(config: simConfig)
    }

    /// The LANDING THRESHOLD record for an approach, or nil when the procedure does not name one.
    ///
    /// Shared so the profile builder and the view's live-position lookup cannot disagree about which
    /// runway they are measuring to — they were two separate `hasSuffix` expressions, and both had the
    /// empty-runway bug.
    static func landingThreshold(airport: String, runway: String) -> CIFPRunway? {
        let r = runway.trimmingCharacters(in: .whitespaces).uppercased()
        guard !r.isEmpty else { return nil }               // circling / point-in-space: no threshold
        return CIFP.runways(airport: airport).first { $0.designator.uppercased().hasSuffix(r) }
    }

    /// Ground elevation along the final approach course, outermost → threshold. Bounded sample count so
    /// this is a fixed cost whatever the segment length.
    private static func sampleApproachTerrain(profile: ApproachProfile,
                                              threshold: Coord?) -> [ApproachTerrainSample] {
        guard let threshold, let outer = profile.stations.first else { return [] }
        let span = outer.distanceToThresholdNm
        guard span > 0.2 else { return [] }
        // The course to walk back along: from the threshold toward the outermost fix.
        guard let outerCoord = profile.outerCoordinate else { return [] }
        let bearing = Geo.bearing(threshold, outerCoord)
        var out: [ApproachTerrainSample] = []
        let steps = 48
        for i in 0...steps {                                            // bounded (rule 2)
            let d = span * Double(steps - i) / Double(steps)
            let c = Geo.destination(from: threshold, bearingDeg: bearing, distanceNm: d)
            guard let e = TerrainElevation.shared.elevationFt(at: c) else { continue }
            out.append(ApproachTerrainSample(distanceNm: d, elevationFt: e))
        }
        assert(out.count <= 49, "sampleApproachTerrain: sample bound")
        return out
    }

    /// Skip (or restore) a published course-reversal hold on the active approach.
    ///
    /// Records the pilot's CHOICE rather than deleting the hold: the pattern stays published and can be
    /// put back, and only a routinely-skipped hold can be toggled (ActiveApproach.setHold refuses the
    /// missed-approach hold, which is the published termination of the go-around).
    func setApproachHold(_ id: String, skipped: Bool) {
        guard var appr = activeApproach else { return }
        appr.setHold(id, skipped: skipped)
        activeApproach = appr
        NSLog("Obelisk: hold %@ %@", id, skipped ? "SKIPPED" : "restored")
    }

    /// Cancel the active approach (does not unwind the route — the pilot may still be flying it).
    ///
    /// Disarming the missed is part of cancelling. Clearing only `activeApproach` left the staged
    /// go-around banner on screen and `pendingMissed` holding the cancelled approach, so accepting it
    /// afterwards replaced the entire flight plan with the missed approach of an approach that was no
    /// longer being flown.
    func clearActiveApproach() {
        activeApproach = nil
        disarmMissedApproach()
    }

    /// Withdraw a staged go-around: drop `pendingMissed` and, if the visible suggestion is that same
    /// go-around, the banner with it. Matching on the id means a live, unrelated ATC suggestion is left
    /// alone. Called wherever the active approach is replaced or cancelled.
    private func disarmMissedApproach() {
        guard let armed = pendingMissed else { return }
        pendingMissed = nil
        if efbSuggestion?.id == "missed-\(armed.airport)-\(armed.ident)" { efbSuggestion = nil }
    }

    /// The approach whose missed sequence is staged in `efbSuggestion`, awaiting the pilot's Accept.
    /// Held so the accept can lay in the WHOLE published missed rather than the generic single direct-to.
    private var pendingMissed: ActiveApproach?

    /// Apply the published missed approach: direct to its first fix from present position, then the rest
    /// of the sequence, ending at the missed-approach hold.
    ///
    /// Clearing the loaded approach is the important part. The approach's own legs stay drawn otherwise,
    /// so a go-around routed correctly to the first missed fix and then straight back through the
    /// approach's transition fix — the aircraft would be shown flying back into the approach it just
    /// abandoned. Going missed means the approach is no longer being flown.
    private func applyMissedApproach(_ a: ActiveApproach) {
        guard !a.missedFixes.isEmpty else { return }               // rule 7
        editPlan { $0.flyMissedApproach(fixes: a.missedFixes, from: presentPosition) }
        dismissedConstraintFix = nil           // the next time down is a new approach
        activeApproach = nil
        pendingMissed = nil
        NSLog("Obelisk: missed approach APPLIED %@ %@ -> %@", a.airport, a.ident,
              a.missedFixes.joined(separator: " "))
    }

    /// Fly the missed approach. Rather than mutating the plan behind the pilot's back, this raises the
    /// SAME one-tap confirmation an ATC instruction does (`efbSuggestion`), so a go-around is reviewed
    /// and accepted through the wiring the pilot already knows — and is logged by the same audit trail.
    /// Accepting routes the aircraft direct to the first missed-approach fix (typically the climb fix,
    /// ending at the published hold).
    func armMissedApproach() {
        guard let a = activeApproach else { return }                      // rule 7
        guard let first = a.missedFixes.first, !first.isEmpty else {
            // No coded missed segment (0.3% of approaches): say so rather than invent a path — the
            // pilot flies the plate's printed missed-approach text.
            detail = "Missed approach not coded for \(a.ident) — fly the plate's printed procedure."
            return
        }
        let raw = "MISSED APPROACH — \(a.name): climb via the published missed, direct \(first)"
        let ins = ATCInstruction(kind: .directTo, target: first, qualifier: "", value: nil, unit: "",
                                 modifier: "", callsign: flightPlan?.callsign ?? "",
                                 rawTranscript: raw, confidence: .high, addressedToOwnship: true)
        efbSuggestion = EFBSuggestion(id: "missed-\(a.airport)-\(a.ident)", instruction: ins,
                                      title: "Fly the missed approach — direct \(first)", source: raw)
        pendingMissed = a          // consumed by acceptEFBSuggestion (see applyMissedApproach)
        Haptics.impact(.medium)
        NSLog("Obelisk: missed approach ARMED %@ %@ direct=%@", a.airport, a.ident, first)
    }

    /// Remove a loaded procedure by kind ("SID"/"STAR"/"IAP", or "" for all).
    func clearLoadedProcedure(kind: String) { editPlan { $0.clearProcedure(kind: kind) } }

    // MARK: Flight-plan edits from the map (tap an object → act on the route)

    /// Apply an edit to the filed plan and reassign it, so the `flightPlan` didSet persists + re-prefetches.
    /// A plan that becomes empty is cleared to nil.
    private func editPlan(_ mutate: (inout FlightPlan) -> Void) {
        var p = flightPlan ?? FlightPlan()
        mutate(&p)
        flightPlan = p.isEmpty ? nil : p
    }

    func addToRoute(_ ident: String) { editPlan { $0.addWaypoint(ident) } }
    func insertInRoute(_ ident: String, at coord: Coord, resolved: [ResolvedLeg]) {
        editPlan { $0.insertWaypointInOrder(ident, at: coord, resolved: resolved) }
    }
    /// Every GPS number on screen, from one place: a fresh Stratux fix, else the live device fix, else the newest
    /// one either of them gave, marked as last known.
    var gpsReadout: GPSReadout {
        if let s = freshStratuxGPS {
            var r = GPSReadout.merge(stratux: s, device: nil)
            r.at = stratuxGPSAt
            return r
        }
        if let f = liveDeviceFix {
            var r = deviceLocation.known.filling(GPSReadout.merge(stratux: nil, device: f), at: f.timestamp,
                                                 isMoving: gpsIntegrity.isMoving)
            r.at = f.timestamp
            return r
        }
        return lastKnownReadout
    }

    /// The device fix, unless a Stratux has been the better witness since. An iPad with no GPS of its own gets
    /// one coarse Wi-Fi position on the ramp and nothing after it. Without this check, a Stratux that dropped
    /// in cruise put the airplane back at the departure airport, drawn as live.
    private var liveDeviceFix: DeviceFix? {
        guard let f = deviceLocation.fix else { return nil }
        guard let s = lastStratuxFix else { return f }
        let heard = deviceLocation.heardAt ?? f.timestamp
        return s.at.timeIntervalSince(heard) <= DeviceLocation.maxArrivalAgeS ? f : nil
    }

    private var lastKnownReadout: GPSReadout {
        let device = deviceLocation.lastFix
        var r: GPSReadout
        if let s = lastStratuxFix, s.at > (device?.timestamp ?? .distantPast) {
            r = GPSReadout.merge(stratux: s.gps, device: nil)
            r.at = s.at
        } else if let device {
            r = deviceLocation.known.filling(GPSReadout.merge(stratux: nil, device: device), at: device.timestamp,
                                             isMoving: gpsIntegrity.isMoving)
            r.at = device.timestamp
        } else {
            return .none
        }
        r.isLastKnown = true
        return r
    }

    /// Where the aircraft is: the FRESH, FIXED Stratux fix when valid, else the device GPS, else the last
    /// place either of them reported. The same point the map draws, so a route never starts from one the map
    /// does not show. nil only before the first fix, or without permission.
    ///
    /// ⚠️ NOT GATED ON THE INTEGRITY STATE. It was, and one odd pair of readings then took away Direct-To, the
    /// nearest list and every position-based warning for a minute, in flight. How good the position is, is
    /// said beside it: `gpsIntegrity`, and `presentPositionIsOld` for one that is no longer current.
    var presentPosition: Coord? { gpsReadout.coord }

    /// `presentPosition` is where the aircraft was when its GPS stopped, not where it is.
    var presentPositionIsOld: Bool { gpsReadout.isLastKnown }

    /// How the approach profile marks its airplane. A Stratux gives no accuracy, and its fix counts as good.
    ///
    /// ⚠️ IT IS QUICKER THAN THE REST OF THE APP TO CALL A FIX OLD. Ten seconds late is nothing on a map. On a
    /// glidepath it is half a mile and three hundred feet, drawn in green. The view asks once a second.
    var profileFixMark: ApproachProfileView.FixMark {
        let r = gpsReadout
        if r.isLastKnown { return .old(age: gpsLastKnownAge ?? "a while") }
        let heard = r.source == .device ? deviceLocation.heardAt : r.at
        if !deviceLocation.isSimulating, (r.groundSpeedKt ?? 0) >= 5, let heard,
           gpsClock().timeIntervalSince(heard) > Self.profileLateS {
            return .old(age: GPSStatusText.age(since: heard, now: gpsClock()))
        }
        if r.altitudeFtMSL == nil { return .noAltitude(age: nil) }
        if let at = r.oldAltitudeAt { return .noAltitude(age: GPSStatusText.age(since: at, now: gpsClock())) }
        return stratuxOwnshipTrusted || gpsIntegrity.isTrustedForGuidance ? .good : .poor
    }
    nonisolated static let profileLateS: TimeInterval = 5

    /// "Last GPS position 2 min ago", or nil while the position is current.
    func lastPositionNote(now: Date? = nil) -> String? {
        let r = gpsReadout
        guard r.isLastKnown, let at = r.at else { return nil }
        return "Last GPS position \(GPSStatusText.age(since: at, now: now ?? gpsClock())) ago"
    }

    /// What the Direct-To question says. The course starts at the last known position when there is no current
    /// one, and by then the airplane may be ten miles on.
    func directToNote(_ ident: String) -> String {
        let r = gpsReadout
        let from = r.isLastKnown
            ? "your last GPS position" + (r.at.map { ", \(GPSStatusText.age(since: $0, now: gpsClock())) old," } ?? "")
            : "your present position"
        return "Draws a direct course from \(from) to \(ident) and clears intermediate waypoints."
    }

    /// Is the aircraft moving, as far as anyone knows? With no live speed the last one stands: GPS that
    /// dropped out, or that has not answered since the app came back, is not a landing.
    var isAircraftMoving: Bool {
        if flightRecorder.isRecording { return true }
        return (gpsReadout.groundSpeedKt ?? deviceLocation.lastKnownSpeedKt ?? 0) >= 5
    }

    /// `isAircraftMoving`, not counting an airplane the desk tools are faking.
    var isRealAircraftMoving: Bool { !deviceLocation.isSimulating && isAircraftMoving }

    // MARK: flight recording (REC control + GPS bar read these; the map bridges flightRecorder.$trail)

    var isRecording: Bool { flightRecorder.isRecording }
    var recordingStartedAt: Date? { flightRecorder.startedAt }

    // MARK: - Transcript logging (opt-in JSONL)

    /// Build or tear down the transcript log store to match `transcriptLoggingEnabled` and (re)inject it
    /// into the live session. Nothing is ever written while off.
    private func applyTranscriptLogging() {
        if transcriptLoggingEnabled {
            if transcriptLogStore == nil {
                transcriptLogStore = TranscriptLogStore(directory: Self.transcriptLogDir(),
                                                        sessionId: UUID().uuidString,
                                                        source: Self.sourceTag(source),
                                                        modelId: activeModel)
            }
            session?.setLogStore(transcriptLogStore)
        } else {
            let store = transcriptLogStore
            transcriptLogStore = nil
            session?.setLogStore(nil)
            if let store { Task { await store.close() } }
        }
    }

    /// Documents directory for the exportable transcript log (offline; visible in the Files app).
    static func transcriptLogDir() -> URL {
        (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
    }

    /// Short source tag for the log.
    static func sourceTag(_ s: SourceKind) -> String {
        switch s {
        case .liveFeed:   return "stream"
        case .stratux:    return "stratux"
        case .obelisk:    return "obelisk"
        case .microphone: return "mic"
        case .usbAudio:   return "usb"
        case .replay:     return "replay"
        }
    }

    /// The transcript log file for the ShareLink export — nil when logging is off or nothing is written yet.
    var transcriptLogFileURL: URL? {
        guard transcriptLoggingEnabled else { return nil }
        let url = Self.transcriptLogDir().appendingPathComponent("atc-transcripts.jsonl")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Flush any buffered log lines to disk (call before exporting so the shared file is complete).
    func flushTranscriptLog() async { _ = await transcriptLogStore?.exportFileURL() }

    /// Mirror `deviceLocation`'s integrity verdict onto this model (nested observables don't republish
    /// their parent) and push it to the transcript log, so every logged transmission carries whether the
    /// position was trustworthy at that moment.
    ///
    /// The log stamp is pushed on EVERY fix, not just on a state change: the stamp carries the position,
    /// and a flight-data record whose coordinate froze at the last integrity transition would be worse
    /// than none. That costs one actor hop per fix, and only while logging is opted in — with no store
    /// there is no hop at all.
    private func observeGPSIntegrity() {
        almanac = GPSAlmanac.loadBundled()
        deviceLocation.$integrity
            .sink { [weak self] verdict in
                guard let self else { return }
                let hadPosition = self.gpsIntegrity.state != .unknown
                self.gpsIntegrity = verdict
                // Permission withdrawn, or Location switched off: the position is gone, and that is no lost signal.
                if hadPosition, verdict.state == .unknown, !self.stratuxOwnshipTrusted { self.gpsAlertPolicy.forgetFlight() }
                if let vs = verdict.verticalSpeedFpm { self.lastVerticalSpeedFpm = vs }
                if !verdict.isApproximate, self.deviceLocation.fix != nil, self.gpsPreciseNoteClosed {
                    self.gpsPreciseNoteClosed = false
                }
                self.gpsFix = self.deviceLocation.lastFix      // the predicted sky, which outlives a lost fix
                self.refreshGPSDerived(verdict: verdict)
                guard let store = self.transcriptLogStore else { return }
                let stamp = GPSLogStamp(assessment: verdict, fix: self.deviceLocation.fix)
                Task { await store.setGPS(stamp) }
            }
            .store(in: &gpsCancellables)
        startGPSStatusTimer()
    }

    /// The last climb or descent measured, for carrying an altitude down once the fixes have stopped.
    private var lastVerticalSpeedFpm: Double?

    /// Recompute everything derived from a new fix: AGL, the predicted sky, and the threat verdict.
    ///
    /// The sky is refreshed on a SLOW cadence (`skyRecomputeS`, or after real movement) because the
    /// constellation changes over minutes while fixes arrive every second or two, and propagating 32
    /// orbits per fix would be pure waste on a device that is also transcribing audio.
    private func refreshGPSDerived(verdict: GPSIntegrityAssessment) {
        // The last fix, not only a live one: where the aircraft was is good enough for which satellites
        // are up, and that is what tells jamming from a bad sky once the fixes stop. AGL goes with the numbers
        // beside it: once they are the last known ones, so is it, and the bar marks both.
        guard let fix = deviceLocation.lastFix else {
            aglResult = .unavailable(.noAltitude)
            gpsGoodSky = false
            refreshGPSStatus()
            gpsThreat = GPSThreatClassifier.classify(integrity: verdict, predictedDOP: nil,
                                                     satellitesAboveMask: nil, now: Date())
            return
        }
        let now = gpsClock()
        let readout = gpsReadout
        let isDeviceNumber = readout.source == .device || liveDeviceFix != nil
        var low = fix                          // with the altitude of a moment ago, when this fix has none
        if fix.altitudeMSLm == nil,
           let a = deviceLocation.known.altitude(at: fix.timestamp, within: NearestAirports.maxAltitudeAgeS) {
            low.altitudeMSLm = a.metres
            low.verticalAccuracyM = a.accuracyM
        }
        aglResult = isDeviceNumber ? TerrainElevation.shared.agl(fix: low, integrity: verdict) : .unavailable(.noAltitude)

        let movedNm = lastSkyComputeCoord.map { Geo.nmBetween($0, fix.coord) } ?? .greatestFiniteMagnitude
        let aged = lastSkyComputeAt.map { now.timeIntervalSince($0) >= Self.skyRecomputeS } ?? true
        if !almanac.isEmpty, aged || movedNm >= Self.skyRecomputeNm {
            lastSkyComputeAt = now
            lastSkyComputeCoord = fix.coord
            let sats = GPSSkyPrediction.satellites(almanac: almanac, at: now, observer: fix.coord,
                                                   observerAltitudeM: fix.altitudeMSLm ?? 0)
            predictedSky = sats
            predictedDOP = GPSSkyPrediction.dop(sats.filter { $0.elevationDeg >= Self.maskDeg },
                                                maskDeg: Self.maskDeg)
        }
        // Gate the geometry the THREAT classifier sees on almanac freshness. This is the safeguard the
        // classifier documents ("with no valid geometry it must fall back to degraded, never guess
        // jamming") — but geometry from a stale almanac is worse than none: it is confidently wrong, and
        // a wrong "good geometry" is exactly what manufactures a false jamming verdict. Past the same
        // 90-day line the Satellites page warns at, the classifier is handed nil so it cannot attribute a
        // bad fix to interference. The Satellites page still SHOWS the aged prediction (clearly labelled
        // old) — that is a display, not an accusation, so the two uses diverge deliberately here.
        let staleDays = almanac.first.map { abs(GPSAlmanac.ageDays($0, at: now)) } ?? .greatestFiniteMagnitude
        let geometryTrusted = !almanac.isEmpty && staleDays <= Self.almanacThreatMaxAgeDays
        let visible = (geometryTrusted && !predictedSky.isEmpty)
                    ? predictedSky.filter { $0.elevationDeg >= Self.maskDeg && $0.healthy }.count
                    : nil
        let dop = geometryTrusted ? predictedDOP : nil
        gpsGoodSky = GPSThreatClassifier.geometryVerdict(dop: dop, satellitesAboveMask: visible,
                                                         config: .init()) == .good
        refreshGPSStatus()                     // before the verdict below, which reads its clock
        gpsThreat = GPSThreatClassifier.classify(integrity: verdict, predictedDOP: dop,
                                                 satellitesAboveMask: visible,
                                                 otherReceiverHasFix: stratuxOwnshipTrusted,
                                                 isLongLoss: gpsAlertPolicy.isLongLoss, now: now)
    }

    /// Past this almanac age the predicted geometry is too drifted to base an interference accusation on,
    /// so the threat classifier is handed nil geometry. Matches the Satellites page's staleness warning.
    /// `nonisolated` because it is an immutable constant with nothing to race on, and the test target
    /// reads it from an `XCTAssert` autoclosure — a nonisolated context, which is an error in Swift 6.
    ///
    /// ⚠️ THIS WAS SILENTLY REVERTED ONCE. Two sessions edit this file, and a wholesale write of an
    /// older copy put `static let` back without a conflict, so build 104 shipped with the warning
    /// returned. If it goes missing again, that is what happened.
    nonisolated static let almanacThreatMaxAgeDays = 90.0

    /// Mask angle for "in view". 5° is the usual aviation receiver mask: below it a signal is skimming
    /// too much atmosphere to contribute usefully, and counting those satellites would flatter the
    /// geometry — which would make the jamming test (good geometry + bad accuracy) fire too readily.
    static let maskDeg = 5.0
    static let skyRecomputeS: TimeInterval = 60
    static let skyRecomputeNm = 25.0

    /// The current merged fix for the recorder to sample — coord from presentPosition (same source order as
    /// the map ownship) paired with the merged alt/speed/track so they agree. nil when there's no GPS.
    func currentBreadcrumbFix() -> BreadcrumbFix? {
        let r = gpsReadout
        guard let coord = r.coord, coord.lat.isFinite, coord.lon.isFinite else { return nil }
        // A lost fix is a gap in the track, not an aircraft standing still. So is a point miles off the path
        // that nothing has confirmed yet: one wild reading would log miles nobody flew.
        guard !r.isLastKnown, r.source == .stratux || !gpsIntegrity.isJumpUnproven else { return nil }
        return BreadcrumbFix(coord: coord, altFt: r.isAltitudeOld ? nil : r.altitudeFtMSL,      // measured, or not logged
                             speedKt: r.isSpeedOld ? nil : r.groundSpeedKt,
                             track: r.isTrackOld ? nil : r.trackDeg, source: r.source)
    }

    /// REC control action: start recording (ensuring the shared GPS feed is up — idempotent, no 2nd session),
    /// or stop and hand the finished flight to the save-to-logbook prompt.
    func toggleFlightRecording(now: Date = Date()) {
        // ⚠️ A RECOVERED RECORDING OWNS THIS BUTTON UNTIL THE PILOT ANSWERS ITS BANNER, and saying
        // so is the point. Without this branch the tap fell through to `startRecording`, which
        // refuses over `.recovered` and returns — so the button did NOTHING, with nothing on screen
        // to explain it. That guard is what stopped the crash destroying the trail, and it created a
        // second silence in the process: the fix for losing the flight looked, from the cockpit,
        // like a dead REC button.
        if flightRecorder.state == .recovered {
            say("Finish the recovered flight first — resume it or save it.",
                icon: "clock.arrow.circlepath", tone: .warn)
            return
        }
        // A flight closed for later comes first: a new recording would take its place on disk.
        if let held = heldFlight { pendingLoggedFlight = held; return }
        if flightRecorder.isRecording {
            // A finger bouncing on REC in turbulence lands before the first GPS sample. It used to end
            // the flight and blame GPS. Answer it, but do not act on it.
            if flightRecorder.justStarted(now: now) {
                say("Recording started. Tap REC again when the flight is over.", icon: "record.circle")
                return
            }
            // ⚠️ THE SHEET OPENS OVER A RECORDING THAT IS STILL RUNNING. REC sits among the map
            // controls, and stopping on the first tap meant a stray touch ended the flight with no
            // way back — the sheet offered only Save or Discard (reported: "what if I clicked it by
            // accident and just want to go back to the map"). Now the sheet's X is that way back
            // (`keepRecording`), and only Save or Discard stops the recorder. A recording that
            // caught nothing still stops at once and says so: there is nothing to go back to.
            if let preview = flightRecorder.previewFlight() {
                pendingLoggedFlight = preview
            } else {
                finishRecording(flightRecorder.stopRecording())
            }
        } else {
            deviceLocation.start()
            flightRecorder.startRecording(aircraftCallsign: selectedAircraft?.callsign)
            // A waiting flight that would not open at launch can open at this tap. The recorder then refuses to
            // start, so show that flight: the tap must not look as if it had started a recording.
            if let held = heldFlight { pendingLoggedFlight = held }
        }
    }

    /// Hand a stopped recording to the save prompt — or say why there is no prompt.
    ///
    /// ⚠️ nil IS NOT AN ERROR AND IT IS NOT NOTHING. It means the recording captured no fix at
    /// all, which happens for a real and ordinary reason: GPS never came up, or the whole recording
    /// ran indoors. Setting `pendingLoggedFlight = nil` and returning left the pilot pressing REC
    /// twice and getting silence, unable to tell a saved flight from an empty one — which reads
    /// exactly like the logbook dropping flights, and is how it was reported.
    private func finishRecording(_ flight: LoggedFlight?) {
        pendingLoggedFlight = flight
        guard flight == nil else { return }                 // the save sheet speaks for itself
        say("Nothing to save — no GPS fix was recorded for that flight.",
            icon: "location.slash", tone: .warn)
    }
    /// The save sheet's X: close it and carry on recording, as if REC had never been tapped. Only
    /// offered over a live recording; a recovered or already-stopped flight has nothing to return to.
    func keepRecording() {
        // A save that failed has stopped the recorder: that flight is closed with `keepFlightForLater`.
        guard flightRecorder.isRecording else { return }
        pendingLoggedFlight = nil
    }

    /// A finished flight that is neither logged nor discarded. REC opens it again.
    var heldFlight: LoggedFlight? { flightRecorder.recoveredPendingSave }

    /// Close the save sheet over a stopped flight and keep the flight, with the pilot's edits. Without this
    /// a save that cannot work (no space, a logbook that will not open) held the map behind the sheet.
    func keepFlightForLater(_ reviewed: LoggedFlight, callsign: String, type: String, notes: String) {
        guard !flightRecorder.isRecording else { keepRecording(); return }
        let kept = flightRecorder.keepForRetry(Self.edited(reviewed, callsign: callsign, type: type, notes: notes))
        pendingLoggedFlight = nil
        say(kept ? "Flight kept, but not in the logbook yet. Tap REC to save it."
                 : "Flight not saved on this device. Keep the app open, and tap REC to try again.",
            icon: "exclamationmark.triangle", tone: .warn)
        assert(heldFlight != nil, "keepFlightForLater: the flight must still be held")
    }

    private static func edited(_ flight: LoggedFlight, callsign: String, type: String, notes: String) -> LoggedFlight {
        var f = flight
        f.aircraftCallsign = callsign.isEmpty ? nil : callsign
        f.aircraftType = type.isEmpty ? nil : type
        f.notes = notes
        return f
    }

    /// Log the flight the pilot REVIEWED, with their edits. A live recording keeps running under the
    /// sheet, but what it adds there is not logged: a sheet left open for three hours after landing
    /// would otherwise put three hours, and any drive home, into the logbook unseen.
    ///
    /// Returns nil when it is saved. Otherwise what to tell the pilot: the sheet stays open, and the
    /// recorder's copies are kept until a save has worked.
    @discardableResult
    func saveFlight(_ reviewed: LoggedFlight, callsign: String, type: String, notes: String) -> String? {
        let f = Self.edited(reviewed, callsign: callsign, type: type, notes: notes)
        let kept = flightRecorder.keepForRetry(f)         // stops the recorder; the copy has this flight's id
        guard logbook.add(f) else {
            pendingLoggedFlight = f
            let why = logbook.blocked ? "The logbook could not be opened."
                                      : "Storage may be full. Free some space, then tap Save flight again."
            return "Not saved. \(why) " + (kept ? "The flight is kept on this device until it is saved."
                                                : "Keep the app open until it is saved, or it may be lost.")
        }
        flightRecorder.clearPendingSave()
        pendingLoggedFlight = nil
        assert(!flightRecorder.isRecording, "saveFlight: the recorder must be stopped")
        // The sheet closing is not an answer. "Did my flight save?" was the reported doubt, and a
        // dismissed sheet looks identical whether it saved or discarded — so it says which.
        say("Flight saved to the logbook.", icon: "checkmark.circle", tone: .good)
        return nil
    }

    /// Throw the flight away — stopping the recorder first if it is still running.
    func discardFlight() {
        if flightRecorder.isRecording { _ = flightRecorder.stopRecording() }
        flightRecorder.clearPendingSave()
        pendingLoggedFlight = nil
        assert(!flightRecorder.isRecording, "discardFlight: the recorder must be stopped")
        // Confirms the destructive choice took effect, for the same reason: the pilot who meant to
        // save and hit the wrong one should find that out now and not at the next launch.
        say("Flight discarded — not added to the logbook.", icon: "trash", tone: .neutral)
    }

    /// Carry on recording into a flight the app died in the middle of. The trail, the distance and the
    /// stop list are already back in memory — this just restarts the sampler and lets it keep appending.
    func resumeRecoveredRecording() {
        deviceLocation.start()              // idempotent; the feed may not be up yet after a relaunch
        flightRecorder.resumeRecovered()
    }

    /// Close off a recovered flight as it stands and hand it to the save prompt — the same prompt a
    /// normally-stopped flight goes to, so there is one save path and not two.
    func saveRecoveredRecording() {
        finishRecording(flightRecorder.stopRecording())
    }

    /// Direct-to originates at PRESENT POSITION (ForeFlight parity), falling back to the filed departure if
    /// there's no GPS fix. Both callers (map "Direct-To" + voice "cleared direct") route through here.
    func directTo(_ ident: String) { editPlan { $0.directTo(ident, from: presentPosition) } }

    // MARK: - NRST (engine-out nearest airports)

    /// Terrain instance for the NRST compute, OFF the main actor. `TerrainElevation.shared` is
    /// main-actor-only by convention; this second mapping is cheap (mmap, no resident copy) and is
    /// only ever touched inside the single in-flight detached compute (`nrstRefreshInFlight`), so
    /// the one-thread-at-a-time discipline the type demands holds.
    ///
    /// `nonisolated(unsafe)` states that discipline to the compiler instead of leaving it as a warning
    /// that becomes a hard error under Swift 6. It is the accurate annotation, not a silencer: declared
    /// inside a `@MainActor` type this constant was implicitly main-actor-isolated, and the detached
    /// compute below reads it from another thread. What makes that sound is the serialization above —
    /// `nrstRefreshInFlight` admits exactly one compute at a time — and NOT any property of
    /// `TerrainElevation`, which is a plain mmap reader with no locking of its own. Anything that starts
    /// a second concurrent NRST compute must give it its own instance.
    private nonisolated(unsafe) static let nrstTerrain = TerrainElevation()

    /// Weather snapshot for the NRST ranker, keyed the way `NearestAirports.wxIdent` looks it up
    /// (the store's own ICAO keys). Ages are computed here so the engine stays clock-free.
    func nrstWeather(from store: MetarStore, now: Date = Date()) -> [String: NRSTWeather] {
        var out: [String: NRSTWeather] = [:]
        for (ident, metar) in store.metars {
            out[ident.uppercased()] = NRSTWeather(category: metar.category, ageMinutes: metar.ageMinutes(at: now))
        }
        return out
    }

    /// Recompute the NRST ranking from the CURRENT trusted position/altitude. View-driven (the panel's
    /// refresh loop); no position or no altitude clears the assessment — an emergency list computed
    /// from a fix the map itself would suppress is worse than none.
    ///
    /// The airport database being unavailable is reported as its OWN state, never as an empty list:
    /// `AirportData` degrades to `[]` on a missing or corrupt (possibly downloaded) cycle, and
    /// rendering that as "no landable airports within 87 NM" would be a confident falsehood on the
    /// emergency path.
    func refreshNRST(weather: [String: NRSTWeather]) async {
        guard scenePhaseActive else { return }      // the list is dropped in the background; keep it so
        guard !nrstRefreshInFlight else { nrstWaitingWeather = weather; return }
        nrstRefreshInFlight = true
        defer { nrstRefreshInFlight = false; nrstWaitingWeather = nil }
        var weather = weather
        for _ in 0..<4 {                            // bounded (rule 2)
            nrstWaitingWeather = nil
            guard let situation = glideSituation() else {
                nrstBlocked = .noPosition
                nrstAssessment = nil
                return
            }
            nrstBlocked = situation.isReachKnown ? nil : .noAltitude
            let epoch = nrstEpoch
            let (assessment, queryable) = await Self.rankNRST(situation, weather: weather)
            if epoch == nrstEpoch {
                nrstAssessment = assessment
                nrstDatabaseAvailable = queryable
                return
            }
            // Dropped while it ran: these ranges are from before the pilot looked away. Whoever came back
            // since is waiting on this pass, so rank again for them now, from here.
            guard let next = nrstWaitingWeather else { return }
            weather = next
        }
    }

    /// One ranking, off the main actor. Only `refreshNRST` calls it, one at a time (see `nrstTerrain`).
    private nonisolated static func rankNRST(_ situation: GlideSituation,
                                             weather: [String: NRSTWeather]) async -> (NRSTAssessment, Bool) {
        await Task.detached(priority: .userInitiated) {
            let radius = NearestAirports.searchRadiusNm(for: situation)
            let airports = AirportData.airportsNear(situation.coord, radiusNm: radius, limit: 256)
            let assessment = NearestAirports.assess(situation: situation, airports: airports,
                                                    runwaysFor: { AirportData.runways(airport: $0) },
                                                    weather: weather, terrain: nrstTerrain,
                                                    now: Date())
            return (assessment, AirportData.isQueryable)
        }.value
    }

    /// What a glide is worked out from, or nil with no position at all.
    ///
    /// With no altitude to trust, live or from the last minute, `isReachKnown` is false: the fields nearby are
    /// still listed, by distance, and none of them is said to be in glide.
    func glideSituation() -> GlideSituation? {
        let readout = gpsReadout
        guard let coord = readout.coord else { return nil }
        let ratio = selectedAircraft?.glideRatio
        let glideRatio = ratio ?? NearestAirports.defaultGlideRatio
        // Pair the vertical sigma with the altitude it actually describes. The readout prefers
        // the STRATUX altitude when its fix is fresh, and the Stratux protocol carries no vertical
        // accuracy — so handing the DEVICE's (often tight, WAAS-class) sigma along with a Stratux
        // altitude would shrink the terrain-sweep margin using an error bar for a different
        // instrument. Only the device's own altitude gets the device's own sigma.
        let liveSigmaM = (readout.source == .device) ? deviceLocation.fix?.verticalAccuracyM : nil
        let known = resolveNRSTAltitude(readout: readout, glideRatio: glideRatio, liveSigmaM: liveSigmaM)
        let altitude = known ?? (ftMSL: 0, sigmaM: nil, ageS: 0)
        var situation = GlideSituation(coord: coord, altitudeFtMSL: altitude.ftMSL,
                                       glideRatio: glideRatio,
                                       isDefaultGlideRatio: ratio == nil,
                                       verticalAccuracyM: altitude.sigmaM,
                                       altitudeAgeS: altitude.ageS,
                                       // No profile selected is a landplane, not an unknown: the
                                       // list must not start offering water because nobody filled
                                       // in an aircraft.
                                       acceptsWater: selectedAircraft?.canLandOnWater ?? false,
                                       acceptsLand: selectedAircraft?.canLandOnLand ?? true)
        situation.isReachKnown = known != nil
        // The turn onto each airport and the headwind toward it — the same allowances the glide bands
        // apply (see `GlideAllowance`). Both drop out cleanly: no usable track, no turn charge; no
        // fresh winds aloft, still air — and the panel header says which.
        situation.trackDeg = GlideAllowance.usableTrack(trackDeg: readout.trackDeg,
                                                        groundSpeedKt: readout.groundSpeedKt)
        situation.bestGlideKts = Double(selectedAircraft?.bestGlideKts ?? 65)
        let groundFt = TerrainElevation.shared.sampleElevationFt(at: coord) ?? 0
        if let w = windAloft.descentMeanWind(at: coord.lat, lon: coord.lon,
                                             fromFtMSL: altitude.ftMSL, groundFt: groundFt) {
            situation.windFromDeg = w.fromDeg
            situation.windKts = w.kts
        }
        return situation
    }

    /// Drop the ranking when nobody can see it.
    ///
    /// The panel's refresh loop deliberately skips the terrain sweeps while the pilot is on another tab
    /// or in standby — but skipping the WORK left the last RESULT on screen, so coming back after ten
    /// minutes on the Plates tab showed rows whose distances, bearings and reachability were computed
    /// from a position ten minutes behind the aircraft, under live DIRECT buttons. A field listed as in
    /// glide could be well out of it by then. Clearing costs one recompute on return (sub-second) and
    /// replaces a confident wrong answer with "Computing glide ranking…", which is true.
    func clearNRSTAssessment() {
        nrstEpoch += 1
        nrstAssessment = nil
    }

    /// The altitude the glide is computed from: the live GPS altitude, else the last known one carried
    /// forward. nil = neither is usable, and the ranking refuses rather than guessing.
    ///
    /// WHY A FALLBACK AT ALL. A receiver that drops to a 2D fix, a Stratux that blips off Wi-Fi, or a
    /// device fix that arrives without altitude all zero out the one number the whole feature scales
    /// off — and they do it transiently, in exactly the seconds after an engine failure when the pilot
    /// is looking at this list. Refusing outright threw the list away for a dropout the airplane
    /// easily outlives.
    ///
    /// WHY IT IS SAFE. The carried altitude only ever goes DOWN, at the still-air sink for this
    /// aircraft's glide ratio (`NearestAirports.glideSinkFpm`) or at the observed descent rate,
    /// whichever is losing height faster — so the estimate errs toward LESS range, never more. The
    /// same descent allowance is added to the vertical sigma, because a number we inferred rather than
    /// measured deserves a wider error bar, and that sigma is what widens the terrain-sweep margin.
    /// Past `NearestAirports.maxAltitudeAgeS` it refuses.
    private func resolveNRSTAltitude(readout: GPSReadout, glideRatio: Double,
                                     liveSigmaM: Double?) -> (ftMSL: Double, sigmaM: Double?, ageS: Double)? {
        let now = gpsClock()
        if !readout.isLastKnown, !readout.isAltitudeOld, let live = readout.altitudeFtMSL, live.isFinite {
            // Stamped with the fix's own time, or the carried age would start late once fixes stop.
            let taken = readout.source == .device ? deviceLocation.fix?.timestamp : nil
            lastKnownAltitude = (ftMSL: live, at: min(taken ?? now, now))
            return (live, liveSigmaM, 0)
        }
        var newest = Self.newerAltitude(lastKnownAltitude, deviceLocation.lastFix)
        if let a = deviceLocation.known.altitude(at: now, within: NearestAirports.maxAltitudeAgeS),
           newest.map({ a.at > $0.at }) ?? true {
            newest = (ftMSL: a.metres * GPSReadout.mToFt, at: a.at)     // the last fix itself may have had none
        }
        guard let last = newest else { return nil }
        let ageS = now.timeIntervalSince(last.at)
        guard ageS >= 0, ageS <= NearestAirports.maxAltitudeAgeS else { return nil }
        // Descend it at the FASTER of "what it was observed doing" and "what a glide costs". A climb is
        // never credited — `verticalSpeedFpm` is negated and floored at zero.
        let observedSinkFpm = max(0, -(lastVerticalSpeedFpm ?? 0))
        let glideSinkFpm = NearestAirports.glideSinkFpm(
            glideRatio: glideRatio, bestGlideKts: selectedAircraft?.bestGlideKts.map(Double.init))
        let sinkFpm = max(observedSinkFpm, glideSinkFpm)
        let carried = NearestAirports.carriedAltitudeFt(lastFtMSL: last.ftMSL, ageS: ageS, sinkFpm: sinkFpm)
        let allowanceM = (last.ftMSL - carried) / GPSReadout.mToFt
        return (carried, (liveSigmaM ?? NearestAirports.defaultVerticalAccuracyM) + allowanceM, ageS)
    }

    /// The later of the altitude NRST last used and the one the receiver last gave, so opening the panel
    /// just after GPS drops out still finds the altitude from seconds ago.
    nonisolated static func newerAltitude(_ kept: (ftMSL: Double, at: Date)?,
                                          _ fix: DeviceFix?) -> (ftMSL: Double, at: Date)? {
        guard let fix, let ft = fix.altitudeMSLft, ft.isFinite else { return kept }
        if let kept, kept.at >= fix.timestamp { return kept }
        return (ftMSL: ft, at: fix.timestamp)
    }

    /// What `engageNRST` did — the UI must not play success cues for a no-op (the emergency control
    /// is exactly where a silent failure is least forgivable).
    enum NRSTEngageResult: Equatable {
        case engaged
        case noTrustedPosition
    }

    /// Engage: snapshot the filed plan, then fly direct to the chosen field from present position.
    ///
    /// Deliberately NO confirm alert — this is the emergency path, and reversibility replaces the
    /// alert: the snapshot restores the exact pre-engage plan with one tap on the banner, and it is
    /// PERSISTED (see `NRSTEngagement.save`) so an app the OS jettisons mid-emergency still comes
    /// back offering the undo rather than stranding the pilot with an unrecoverable filed plan.
    /// Re-engaging while engaged retargets and keeps the ORIGINAL snapshot.
    @discardableResult
    func engageNRST(_ candidate: NRSTCandidate) -> NRSTEngageResult {
        // Gate matches directTo's anchor: with no position at all, FlightPlan.directTo would silently
        // anchor at the FILED DEPARTURE, drawing an emergency course from an airport hours behind.
        guard presentPosition != nil else { return .noTrustedPosition }
        // NOT `nrstEngagement?.priorPlan ?? flightPlan`: `priorPlan` is itself optional, so optional
        // chaining flattens "engaged with a nil snapshot" (the pilot had no filed plan) into the same
        // nil as "not engaged", and the fallback would then snapshot the ALREADY-MUTATED direct-to
        // plan — making Restore file a plan the pilot never created.
        let prior: FlightPlan? = nrstEngagement != nil ? nrstEngagement?.priorPlan : flightPlan
        // Same rule as `prior`, and — like `prior` — it must be held in a LOCAL across `editPlan`.
        // Re-engaging while engaged RETARGETS: `editPlan` is synchronous, so the `flightPlan` didSet
        // runs INSIDE it, reaches `reconcileNRSTEngagement`, sees the new destination differ from the
        // engagement's routeTarget and clears BOTH the engagement and this snapshot. `prior` survives
        // that because it was already captured; the approach snapshot was not, so a pilot who tapped
        // DIRECT to one field and then to a better one as the list re-ranked came back from Restore
        // with their route restored and the approach silently un-armed — no ARMED MISSED at minimums.
        // Re-asserted after `editPlan` below for exactly that reason.
        let priorApproach: ActiveApproach? = nrstEngagement != nil ? nrstPriorApproach : activeApproach
        let airport = candidate.airport
        let target = NearestAirports.routeTarget(for: airport) {
            NavDatabase.resolve($0, near: airport.coord)
        }
        editPlan { plan in
            plan.directTo(target, from: presentPosition)
            // A present-position re-anchor MUST drop the loaded procedures, exactly as `joinApproach`
            // and `flyMissedApproach` do. `directTo` alone keeps them by design, which on an IFR
            // arrival drew the emergency course as ownship → the old SID → the old STAR → the
            // abandoned airport's approach → the NRST field, put tens of miles into DIST/ETE, and —
            // worst — left `activeApproach` reconciled ON, so the ARMED "fly the missed approach"
            // control for the airport just abandoned stayed one tap from replacing the glide.
            plan.clearProcedure(kind: "")
        }
        // AFTER editPlan, because a RETARGET's own didSet just cleared it (see `priorApproach` above).
        // Deliberately only here: hoisting this anywhere the reconcile also runs would hand a pilot who
        // redirected by some UNRELATED route — an accepted "cleared direct", a typed edit — a stale
        // approach on Restore, which is the case reconcileNRSTEngagement exists to defend against.
        nrstPriorApproach = priorApproach
        nrstEngagement = NRSTEngagement(ident: airport.ident,
                                        displayIdent: airport.icao.isEmpty ? airport.ident : airport.icao,
                                        name: airport.name, coord: airport.coord,
                                        routeTarget: target,
                                        engagedAt: Date(), priorPlan: prior,
                                        frequencyLine: NearestAirports.frequencyLine(
                                            from: AirportData.frequencies(airport: airport.ident)))
        return .engaged
    }

    /// Un-engage and put the pre-engage plan back exactly as filed (nil restores "no plan"), and re-arm
    /// the approach the engage dropped.
    func restoreNRSTPlan() {
        guard let engagement = nrstEngagement else { return }
        let approach = nrstPriorApproach                     // read BEFORE the didSet chain clears it
        flightPlan = engagement.priorPlan                    // didSet: reconciles the approach + engagement
        nrstEngagement = nil
        // Re-arm ONLY if the restored plan actually holds that approach. The plan is the single source of
        // truth for "an approach is loaded" (see `reconcileActiveApproach`), so restoring approach state
        // the plan does not back would put a live ARMED MISSED — one tap from replacing the whole route
        // with a go-around — on an approach that is no longer filed. The pilot's SKIPPED-hold choices ride
        // along inside the snapshot, so a course reversal they had already declined does not come back.
        if let approach, let loaded = flightPlan?.approachProcedure,
           loaded.airport == approach.airport, loaded.ident == approach.ident {
            activeApproach = approach
        }
        nrstPriorApproach = nil
    }

    /// Retire the banner but KEEP flying the direct-to — the pilot has committed to the field. This
    /// gives up the undo, which is why the control says so — including the approach snapshot, which
    /// only exists to serve that undo.
    func endNRST() { nrstEngagement = nil; nrstPriorApproach = nil }

    /// Drop the engagement when the plan is no longer flying to the engaged field.
    ///
    /// Called from the `flightPlan` didSet, because a route can be redirected by paths that know
    /// nothing about NRST — the map's own Direct-To, a voice "cleared direct" the pilot accepts, an
    /// approach load, a typed route edit. Without this the red ENGINE OUT — DIRECT <field> banner
    /// kept asserting a course the aircraft was no longer flying, with a live Restore that would
    /// overwrite whatever the pilot had since chosen. Also drops it once the field is reached
    /// (destination cleared), so the strip does not outlive the emergency.
    private func reconcileNRSTEngagement() {
        guard let engagement = nrstEngagement else { return }
        let destination = (flightPlan?.destination ?? "").uppercased()
        // The approach snapshot exists only to serve the banner's undo, so it dies with the banner —
        // otherwise a pilot who redirected by some other route (a voice "cleared direct" they accepted,
        // a typed edit) could later engage and restore NRST and be handed an approach snapshot taken
        // before that unrelated redirect.
        if destination != engagement.routeTarget.uppercased() { nrstEngagement = nil; nrstPriorApproach = nil }
    }
    func setDeparture(_ ident: String) { editPlan { $0.setDeparture(ident) } }
    func setDestination(_ ident: String) { editPlan { $0.setDestination(ident) } }
    func removeFromRoute(_ ident: String) { editPlan { $0.removeWaypoint(ident) } }

    // MARK: Flight-plan strip (live editing — no Save button)

    /// Commit the strip's free-form route string to the filed plan: "KMSP GEP GOPHR1 KORD" parses
    /// into departure / enroute / destination (`FlightPlan.parseRoute`, the same tolerant grammar
    /// as the old paste box). Everything else on the plan (callsign, aircraft, altitude, loaded
    /// procedures) is preserved. Mirrors the old editor's side effect: an empty live-feed airport
    /// context is prefilled from the departure so the corrector grounds immediately.
    func commitRouteString(_ text: String) {
        let parsed = FlightPlan.parseRoute(text, current: flightPlan)
        let dropped = flightPlan?.proceduresDropped(ifDeparture: parsed.departure ?? "",
                                                    destination: parsed.destination ?? "") ?? []
        editPlan { p in
            p.departure = parsed.departure ?? ""
            p.destination = parsed.destination ?? ""
            p.route = parsed.route
            p.savedAt = Date()
            p.reconcileProceduresWithEndpoints()   // typed edit re-anchors → stale procedures drop
        }
        if !dropped.isEmpty {
            say("The new route removed: \(dropped.joined(separator: ", ")).", icon: "exclamationmark.triangle", tone: .warn)
        }
        if airport.isEmpty, let dep = parsed.departure, !dep.isEmpty { airport = dep }
    }

    /// Import a Garmin/ForeFlight `.fpl` file (share-sheet "Open in Obelisk" or the strip's Import
    /// button) — the route replaces the filed departure/enroute/destination; callsign/altitude/aircraft
    /// are untouched (an FPL carries no aircraft). Returns false when the file isn't a parseable plan.
    @discardableResult
    func importFPL(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Bound the read BEFORE pulling the whole file into memory on the main actor — a .fpl is a few KB;
        // anything past 4 MB isn't a flight plan and must not block the UI or balloon memory (M2, rule 7).
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 4_000_000 else {
            detail = "Couldn’t import \(url.lastPathComponent): file is too large to be a flight plan."
            return false
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let route = ForeFlightImport.routeString(fromFPL: data) else {
            detail = "Couldn’t read a route from \(url.lastPathComponent)."   // surface failure, not silence
            return false
        }
        commitRouteString(route)
        detail = "Imported route from \(url.lastPathComponent)."
        return true
    }

    /// Set the planned cruise altitude from the strip's altitude box (nil clears it).
    func setCruiseAltitude(_ feet: Int?) {
        let bounded = feet.map { min(max($0, 0), 60_000) }                // sanity bound (rule 7)
        editPlan { $0.cruiseAltitudeFt = (bounded ?? 0) > 0 ? bounded : nil }
    }

    // MARK: ATC-assigned values (accepted EFB clearances; reversible, display-only, X-to-clear)

    /// Set (or clear, with nil / a non-positive value) the ATC-assigned altitude in feet. Clamped (rule 7).
    func setAssignedAltitude(_ feet: Int?) {
        guard let feet, feet > 0 else { editPlan { $0.assignedAltitudeFt = nil }; return }
        editPlan { $0.assignedAltitudeFt = min(max(feet, 0), 60_000) }
    }

    /// Set (or clear) the ATC-assigned heading in degrees (1…360).
    func setAssignedHeading(_ deg: Int?) {
        guard let deg, deg >= 1, deg <= 360 else { editPlan { $0.assignedHeadingDeg = nil }; return }
        editPlan { $0.assignedHeadingDeg = deg }
    }

    /// Set (or clear) the ATC-assigned airspeed in knots. Clamped to a sane band.
    func setAssignedSpeed(_ kt: Int?) {
        guard let kt, kt > 0 else { editPlan { $0.assignedSpeedKt = nil }; return }
        editPlan { $0.assignedSpeedKt = min(max(kt, 40), 450) }
    }

    /// Set (or clear) the ATC-assigned transponder squawk (4 octal digits).
    func setAssignedSquawk(_ code: String?) {
        let c = (code ?? "").filter(\.isNumber)
        guard c.count == 4, c.allSatisfy({ "01234567".contains($0) }) else { editPlan { $0.assignedSquawk = nil }; return }
        editPlan { $0.assignedSquawk = c }
    }

    /// Set (or clear) the active/assigned COM frequency label ("<Facility> NNN.NN"). Display-only — the
    /// app tunes no radio. Validated to the VHF COM airband.
    func setActiveFrequency(_ mhz: String?, facility: String = "") {
        let f = (mhz ?? "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(f), v >= 118.0, v <= 136.975 else { editPlan { $0.activeFrequency = nil }; return }
        editPlan { $0.activeFrequency = facility.isEmpty ? f : facility.capitalized + " " + f }
    }


    /// Set the alternate airport from the strip's alternate box (empty clears it).
    func setAlternate(_ ident: String) {
        let id = ident.trimmingCharacters(in: .whitespaces).uppercased()
        guard id.count <= 8 else { return }                               // sanity bound (rule 7)
        editPlan { $0.alternate = id }
    }

    /// The saved aircraft matching the filed callsign (drives the strip chip's checkmark + the
    /// trip-stats performance numbers).
    var selectedAircraft: AircraftProfile? {
        guard let callsign = flightPlan?.callsign, !callsign.isEmpty else { return nil }
        return aircraftProfiles.first { $0.callsign.caseInsensitiveCompare(callsign) == .orderedSame }
    }

    /// The aircraft the turn-back prompt asks about: a filed departure, a selected fixed-wing aircraft,
    /// and no turn-back number of the pilot's own. nil otherwise, which keeps the banner silent.
    var turnbackPromptAircraft: AircraftProfile? {
        guard let plan = flightPlan, !plan.departure.trimmingCharacters(in: .whitespaces).isEmpty,
              let a = selectedAircraft, a.isRotorcraft != true, a.turnbackMinimumFtAGL == nil else { return nil }
        return a
    }
    /// Dismissed for the session, like the data-currency banner: a new launch asks again.
    @Published var turnbackPromptDismissed = false
    /// Set by the prompt banner; the flight-plan strip, which owns the aircraft editor, answers it.
    @Published var requestTurnbackEdit = false

    /// Fly `profile`: copy its callsign/type into the filed plan (the single source the EFB
    /// ownship gate + corrector grounding read) and refresh the stats its performance drives.
    func selectAircraft(_ profile: AircraftProfile) {
        guard !profile.isEmpty else { return }                            // param check (rule 7)
        editPlan { p in
            p.callsign = profile.callsign.uppercased()
            p.aircraftType = profile.type
        }
        refreshTripStats()                                                // perf numbers changed
    }

    /// Does another saved aircraft already have this callsign? The filed plan names its aircraft by
    /// callsign alone, so with two the numbers of the first one listed are used for both.
    func callsignInUse(_ callsign: String, except id: UUID) -> Bool {
        let want = callsign.trimmingCharacters(in: .whitespaces)
        guard !want.isEmpty else { return false }
        return aircraftProfiles.contains {
            $0.id != id && $0.callsign.trimmingCharacters(in: .whitespaces)
                .caseInsensitiveCompare(want) == .orderedSame
        }
    }

    /// Would saving `profile` CREATE a duplicate callsign? Duplicates saved before this check existed stay
    /// editable: a pilot must be able to correct their numbers without renaming either one first.
    func makesDuplicateCallsign(_ profile: AircraftProfile) -> Bool {
        guard callsignInUse(profile.callsign, except: profile.id) else { return false }
        guard let stored = aircraftProfiles.first(where: { $0.id == profile.id }) else { return true }
        return stored.callsign.trimmingCharacters(in: .whitespaces)
            .caseInsensitiveCompare(profile.callsign.trimmingCharacters(in: .whitespaces)) != .orderedSame
    }

    /// Add or update a profile (matched by id), then fly it. Bounded by the store cap — a NEW
    /// profile at the cap is rejected outright (not silently selected-but-unsaved, which would
    /// leave the plan's callsign pointing at a profile that doesn't exist).
    func saveAircraft(_ profile: AircraftProfile) {
        guard !profile.isEmpty, !makesDuplicateCallsign(profile) else { return }   // param check (rule 7)
        if let i = aircraftProfiles.firstIndex(where: { $0.id == profile.id }) {
            aircraftProfiles[i] = profile
        } else if aircraftProfiles.count < AircraftStore.maxProfiles {
            aircraftProfiles.append(profile)
        } else {
            return                                                        // hangar full → reject whole save
        }
        selectAircraft(profile)
    }

    /// Correct a saved aircraft WITHOUT filing it. The hangar editor (Settings → Aircraft, and the
    /// strip's "Manage aircraft…") calls this; the flight-plan strip's own add/edit calls
    /// `saveAircraft`, which also files it.
    ///
    /// ⚠️ WHY THESE ARE TWO METHODS AND NOT A FLAG ON ONE. `saveAircraft` ends in
    /// `selectAircraft`, which overwrites the filed plan's callsign and aircraft type. That is right
    /// when the pilot adds an airplane from the flight-plan strip — they added it to fly it — and
    /// wrong when they correct a landing distance in a settings list, which would silently re-file
    /// the plan for whichever airplane they happened to tap. Managing the hangar is not choosing
    /// today's airplane, and a pilot mid-flight must be able to fix a typo without touching either.
    ///
    /// THE ONE CASE THE PLAN MUST STILL FOLLOW is a corrected tail number on the airplane that is
    /// already filed. `selectedAircraft` matches the plan to a profile BY CALLSIGN, not by id, so
    /// renaming "N8925T" to "N8925Q" would otherwise leave the plan pointing at a callsign no
    /// profile has: the strip's checkmark would vanish and the trip stats would quietly drop back to
    /// "–" with nothing to explain it. Same airplane, corrected tail, so the plan is corrected too.
    func updateAircraft(_ profile: AircraftProfile) {
        guard !profile.isEmpty, !makesDuplicateCallsign(profile) else { return }   // param check (rule 7)
        guard let i = aircraftProfiles.firstIndex(where: { $0.id == profile.id }) else {
            saveAircraft(profile)          // not in the hangar yet — that is an add, and an add files
            return
        }
        // Read BEFORE the write, while the stored profile still carries the old callsign the plan
        // was matched on.
        let wasFiled = selectedAircraft?.id == profile.id
        aircraftProfiles[i] = profile
        if wasFiled {
            selectAircraft(profile)        // carries a corrected tail onto the filed plan, + stats
        } else {
            // Cheap, and it covers the case where this edit changed WHICH profile the plan resolves
            // to — a callsign edited to match the filed one hands the stats a different airplane.
            refreshTripStats()
        }
    }

    /// Remove a profile from the hangar (the filed plan's callsign is left as-is — the plan, not
    /// the hangar, is the source of truth for the current flight). Stats refresh because the
    /// deleted profile's cruise/burn numbers may have been feeding ETE/FUEL.
    func deleteAircraft(_ profile: AircraftProfile) {
        aircraftProfiles.removeAll { $0.id == profile.id }
        refreshTripStats()
    }

    /// Recompute the trip-stats row OFF-MAIN (route resolution parses the nav DB / CIFP). Epoch
    /// discards a superseded async build (same pattern as `refreshEFBGrounding`); it is bumped
    /// BEFORE the empty-plan early-out so clearing the plan also invalidates any build in flight.
    /// Distance is computed over the SENDABLE plan (approach + orphaned procedures dropped) so
    /// DIST matches the route actually handed to ForeFlight — the raw plan would add the coded
    /// approach INCLUDING its missed-approach segment to the total.
    func refreshTripStats() {
        tripStatsEpoch += 1
        guard let plan = flightPlan, !plan.isEmpty else {
            tripStats = nil; resolvedRoute = []
            constraintRoute = []; dismissedConstraintFix = nil    // else the ALT advisory judges a route that is gone
            constraintRouteKey = []
            refreshRouteGlideExposure(route: [])
            return
        }
        let epoch = tripStatsEpoch
        // A different route or procedure is a different leg, even when it reaches the same fix.
        let routeKey = plan.fullRoute.map(\.ident) + plan.loadedProcedures.map { "\($0.kind) \($0.airport) \($0.ident) \($0.transition)" }
        if routeKey != constraintRouteKey { constraintRouteKey = routeKey; dismissedConstraintFix = nil }
        let sendable = ForeFlightExport.sendablePlan(plan)
        let kts = selectedAircraft?.cruiseKts
        let gph = selectedAircraft?.burnGPH
        Task {
            let out = await Task.detached(priority: .utility) { () -> (TripStats?, [ResolvedLeg], [ResolvedLeg]) in
                _ = NavDatabase.count                                     // warm the nav DB off-main
                let legs = ProcedureRoute.resolve(sendable)
                // The full plan too, for its published constraints — the sendable plan has no approach.
                let full = ProcedureRoute.resolve(plan)
                return (TripStats.compute(points: legs.map(\.coord), cruiseKts: kts, burnGPH: gph), legs, full)
            }.value
            guard epoch == tripStatsEpoch else { return }                 // superseded → discard
            tripStats = out.0
            resolvedRoute = out.1                                         // cached for the live GPS-bar ETAs
            constraintRoute = out.2
            refreshRouteGlideExposure(route: out.1.map(\.coord))
        }
    }

    // MARK: Route glide exposure (preflight)

    /// How much of the filed route is out of glide of every runway at the planned altitude, and the
    /// lowest altitude that brings the longest gap under `glideGapTargetMinutes`. Nil with no plan, no
    /// cruise altitude, or before the first computation lands. See `RouteGlideExposure`.
    @Published private(set) var routeGlideExposure: RouteGlideExposure.Result?
    @Published private(set) var routeGlideSuggestion: RouteGlideExposure.Result?
    /// The exposed stretches as polylines along the route they were measured on — what both map engines
    /// draw (see `RouteGlideExposure.gapLines`). Empty with no exposure.
    @Published private(set) var routeGlideGapLines: [[Coord]] = []
    /// Map-layers switch for those stretches. On by default: they only exist once a pilot files a route
    /// with a cruise altitude, and then they are the point.
    @Published var showRouteGlideGaps = (UserDefaults.standard.object(forKey: "atc.map.glideGaps") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showRouteGlideGaps, forKey: "atc.map.glideGaps") }
    }
    private var routeGlideEpoch = 0
    /// A gap shorter than this at cruise is not worth climbing for — the suggestion's target.
    nonisolated static let glideGapTargetMinutes = 10.0     // read inside the detached assessment

    /// Recompute the exposure OFF-MAIN — one airport-list assessment per route mile, plus a climb search.
    /// Epoch-guarded like `refreshTripStats`, so an edit mid-computation discards the stale answer.
    func refreshRouteGlideExposure(route: [Coord]) {
        routeGlideEpoch += 1
        let epoch = routeGlideEpoch
        guard route.count >= 2, let alt = flightPlan?.cruiseAltitudeFt.map(Double.init), alt > 0 else {
            routeGlideExposure = nil
            routeGlideSuggestion = nil
            routeGlideGapLines = []
            return
        }
        let ratio = selectedAircraft?.glideRatio ?? NearestAirports.defaultGlideRatio
        let vbg = Double(selectedAircraft?.bestGlideKts ?? 65)
        let tas = selectedAircraft?.usableCruiseKts
        let water = selectedAircraft?.canLandOnWater ?? false            // as NRST judges it
        let land = selectedAircraft?.canLandOnLand ?? true
        let winds = windAloft.freshFieldSet                              // Sendable snapshot, or nil
        Task {
            let out = await Task.detached(priority: .utility) { () -> (RouteGlideExposure.Result?,
                                                                       RouteGlideExposure.Result?,
                                                                       [[Coord]]) in
                let world = RouteGlideExposure.World(
                    airportsNear: { AirportData.airportsNear($0, radiusNm: $1, limit: 256) },
                    runwaysFor: { AirportData.runways(airport: $0) },
                    terrain: Self.nrstTerrain,
                    windAt: { c, from, ground in
                        winds?.descentMeanWind(at: c.lat, lon: c.lon, fromFtMSL: from, groundFt: ground)
                    })
                let now = RouteGlideExposure.evaluate(route: route, altitudeFtMSL: alt, glideRatio: ratio,
                                                      bestGlideKts: vbg, acceptsWater: water,
                                                      acceptsLand: land, world: world)
                let target = (tas ?? 90) * Self.glideGapTargetMinutes / 60
                let better = (now?.longestGapNm ?? 0) > target
                    ? RouteGlideExposure.lowestAltitude(
                        closingGapsTo: target, route: route,
                        startFtMSL: alt + RouteGlideExposure.altitudeStepFt,
                        glideRatio: ratio, bestGlideKts: vbg, acceptsWater: water,
                        acceptsLand: land, world: world)
                    : nil
                return (now, better, RouteGlideExposure.gapLines(now, along: route))
            }.value
            guard epoch == routeGlideEpoch else { return }               // superseded → discard
            routeGlideExposure = out.0
            routeGlideSuggestion = out.1
            routeGlideGapLines = out.2
        }
    }

    /// The route resolved from the FULL plan, purely to carry published leg constraints.
    ///
    /// It cannot share `resolvedRoute`, which is resolved from the SENDABLE plan — and that drops the
    /// approach, which is exactly where the crossing restrictions that matter live. Keeping them
    /// separate also leaves DIST/ETE and the ForeFlight export semantics untouched.
    @Published private(set) var constraintRoute: [ResolvedLeg] = []

    /// The leg index whose constraint warning the pilot dismissed, so it stays quiet for that leg only
    /// and re-arms on the next one.
    /// Keyed by the leg's IDENT, not its index: a route edit renumbers the indices, and a dismissal
    /// keyed by number would then silence a completely different fix.
    private var dismissedConstraintFix: String?
    /// The route and procedures that dismissal was made on.
    private var constraintRouteKey: [String] = []

    /// Is the leg the pilot silenced behind the aircraft? Wants a later leg AND some distance past the
    /// fix, because the active leg flickers at the turn and would re-raise a warning just dismissed.
    nonisolated static func constraintLegPassed(dismissed: String, route: [(ident: String, coord: Coord)],
                                                here: Coord) -> Bool {
        guard route.count >= 2, let i = route.lastIndex(where: { $0.ident == dismissed }) else { return false }
        return RouteETAs.activeLeg(route.map(\.coord), present: here).index > i
            && Geo.nmBetween(here, route[i].coord) >= 1
    }

    private func rearmConstraintWarningIfPassed() {
        guard let fix = dismissedConstraintFix, let here = presentPosition else { return }
        if Self.constraintLegPassed(dismissed: fix, route: constraintRoute.map { ($0.ident, $0.coord) },
                                    here: here) { dismissedConstraintFix = nil }
    }

    // MARK: Data currency (app-wide staleness sweep)

    /// The worst currency across the app's dated aeronautical datasets, or nil when all are current.
    /// Recomputed at launch and on every foreground — a cycle can roll over while the app is backgrounded,
    /// and 0901Z lands mid-flight often enough to matter.
    @Published private(set) var staleDataSummary: StaleDataSummary?
    /// Session-only: a dismissal should not survive a relaunch, because the data is still stale.
    @Published var dataCurrencyBannerDismissed = false
    /// What had expired at the last sweep. Something joining it is news the pilot has not dismissed.
    private var expiredDatasets: Set<String> = []

    func refreshDataCurrency(now: Date = Date()) {
        var sources: [(name: String, provenance: DataProvenance)] = [("Procedures", CIFP.provenance)]
        let plates = Procedures.provenance
        if plates.effective != nil, plates.expires != nil { sources.append(("Plates", plates)) }
        sources.append(("Airports", AirportData.provenance))
        sources.append(("Charts", ChartLibrary.shared.servedProvenance))
        // Airspace was absent from this sweep entirely until it gained a cycle — 2,829 Class B/C/D
        // and SUA features that could not be reported stale because nothing dated them.
        NavDatabase.primeAirspaceProvenance()
        sources.append(("Airspace", NavDatabase.airspaceProvenance))
        var expired: Set<String> = []
        for s in sources.prefix(32) {
            if case .expired = s.provenance.currency(asOf: now) { expired.insert(s.name) }
        }
        if !expired.isSubset(of: expiredDatasets), dataCurrencyBannerDismissed { dataCurrencyBannerDismissed = false }
        expiredDatasets = expired
        // Only when it changed: this now runs as chart packs land, and assigning redraws every screen that watches the model.
        let summary = StaleDataSummary.make(sources: sources, asOf: now)
        if summary != staleDataSummary { staleDataSummary = summary }
    }

    /// Published altitude restriction on the leg being flown, when the aircraft is outside it by more
    /// than the GPS/barometric datum spread can explain. nil means say nothing — see LegConstraintCheck
    /// for every reason that is the honest answer.
    var constraintWarning: LegConstraintCheck.Warning? {
        guard constraintRoute.count >= 2, let here = presentPosition else { return nil }
        let leg = RouteETAs.activeLeg(constraintRoute.map(\.coord), present: here)
        guard leg.index < constraintRoute.count else { return nil }
        guard dismissedConstraintFix != constraintRoute[leg.index].ident else { return nil }
        let target = constraintRoute[leg.index]
        guard let constraint = target.constraint else { return nil }
        // Altitude and the accuracy that qualifies it must come from the SAME fix. The merged readout is
        // Stratux-preferred, but the Stratux publishes no vertical accuracy — so reading altitude from
        // the merge while gating on the iPad's accuracy judged one device's number by another device's
        // error bars. This check deliberately uses the DEVICE fix for both: it is the only source that
        // states how well it knows its own altitude, and an unqualified altitude is exactly what this
        // check refuses to speak from.
        //
        // The LAST fix, live or not, whatever its state: a pilot who is low on a leg is still low when GPS
        // drops out. The strip says so when it is old. How well the altitude is known is checked below.
        // Only while the device is the one giving the position: beside a live Stratux, an old device altitude
        // belongs to another part of the flight.
        let device = liveDeviceFix ?? (gpsReadout.source == .device ? deviceLocation.lastFix : nil)
        let known = device.flatMap { deviceLocation.known.altitude(at: $0.timestamp, within: NearestAirports.maxAltitudeAgeS) }
        let altitude = known.map { $0.metres * GPSReadout.mToFt }
        let verticalAccuracy = known?.accuracyM
        return LegConstraintCheck.evaluate(constraint: constraint,
                                           fix: target.ident,
                                           altitudeFtMSL: altitude.map { Int($0.rounded()) },
                                           crossTrackNm: leg.crossTrackNm,
                                           distanceToFixNm: Geo.nmBetween(here, target.coord),
                                           verticalAccuracyM: verticalAccuracy,
                                           integrityOK: device != nil)
    }

    /// Silence the current leg's constraint warning. It returns on the next leg, per the pilot's setting
    /// — an acknowledged deviation on this leg says nothing about the next one.
    func dismissConstraintWarning() {
        guard constraintRoute.count >= 2, let here = presentPosition else { return }
        let i = RouteETAs.activeLeg(constraintRoute.map(\.coord), present: here).index
        guard i < constraintRoute.count else { return }
        dismissedConstraintFix = constraintRoute[i].ident
    }

    /// Live ETAs down the filed route from PRESENT POSITION at the CURRENT ground speed — feeds the GPS bar.
    /// nil when there's no route / fix / usable ground speed. Cheap: reads the cached resolvedRoute.
    var liveETAs: RouteETAs? {
        let gs = gpsReadout.groundSpeedKt       // the last known one once GPS stops; the bar marks it
        return RouteETAs.compute(route: resolvedRoute.map { ($0.ident, $0.coord) },
                                 present: presentPosition, groundSpeedKt: gs)
    }

    // MARK: Chart prefetch (background — so the map opens instantly)

    /// The raster layers worth pre-downloading: the remembered layer when it's a chart, else VFR sectional.
    private var prefetchChartLayers: [ChartLayer] { chartLayer.isRaster ? [chartLayer] : [.sectional] }

    /// Landability coverage for the route is OFFERED, never fetched: a cell is about 88 MB, so this only counts what
    /// is missing and lets the Downloads screen say so.
    private func countLandabilityGap() {
        guard let legs = flightPlan?.fullRoute, !legs.isEmpty else { return }
        Task {
            let points = await Task.detached(priority: .utility) {
                _ = NavDatabase.count
                return RouteResolver.resolve(legs).points
            }.value
            let rects = ChartGeo.routeRects(points)
            guard !rects.isEmpty else { return }
            lzRouteCoverageGap = LZPackLibrary.shared.missingCells(covering: rects).count
        }
    }

    /// Bring this device's charts and plates up to what the pilot needs, on launch and each foreground: the filed
    /// flight first, then what was asked for and has not arrived, then around the device, then the next cycle.
    func prefetchChartsOnLaunch() {
        let layers = prefetchChartLayers
        let stratux = stratuxGPS?.coordinate
        Task {
            // HEAT/BATTERY: this can pull hundreds of MB of packs. Let the launch settle first.
            // Set the queue depth before any bulk work is scheduled, not after.
            await NetworkActivity.shared.refreshLimitFromPath()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !diagnosticActive { await flightPacker.appBecameActive(flightPlan) }
            countLandabilityGap()
            // Everything here asks `DownloadPolicy`, the pilot's own setting. In its own task, because it can take an
            // hour.
            let library = ChartLibrary.shared
            library.watchConnection()
            Task {
                await library.resumeDownloads()
                if let here = await library.nearestFix(preferring: stratux) {
                    await library.prefetchAround(here, layers: layers)
                }
                await library.precacheNextCycle()
            }
            Task { await offerFullChartsOnce() }
            // The nav manifest was previously fetched ONLY when the pilot opened the Downloads
            // screen, so a device that never visits it could not discover a staged cycle at all.
            await NavDataLibrary.shared.refresh()
            await NavDataLibrary.shared.precacheNext()
        }
    }

    /// Wait for a quiet moment and offer the whole US set, once per install. Bounded: about ten minutes.
    private func offerFullChartsOnce() async {
        guard !offeringFullCharts, FullChartOffer.isAllowedHere else { return }
        offeringFullCharts = true
        defer { offeringFullCharts = false }
        for _ in 0..<60 {
            guard !FullChartOffer.isAnswered(), scenePhaseActive else { return }
            if !movingLikeAFlight, !needsOnboarding, !showWhatsNew, !standby, !FullChartOffer.somethingIsPresented,
               let offer = await FullChartOffer.current(ChartLibrary.shared) {
                fullChartOffer = offer
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }

    func answerFullChartOffer(_ yes: Bool) {
        let layers = fullChartOffer?.layers ?? []
        fullChartOffer = nil
        FullChartOffer.setAnswered()
        if yes { ChartLibrary.shared.startBulkDownload(layers: layers) }
    }

    // MARK: ADS-B live traffic

    /// Whether adsb.lol (internet) ADS-B should be polling now. It's a standalone TRAFFIC LAYER: it
    /// runs whenever the layer is toggled on and the app is foregrounded (standby off) — independent of a
    /// transcription session (mirrors how the Stratux link streams). Suppressed while the Stratux link is
    /// streaming (that path provides traffic on-board, works offline); both publish into the same
    /// `applyTraffic`, so at most one runs.
    private var adsbActive: Bool {
        adsbStreamingEnabled && !stratuxTrafficSupplying && scenePhaseActive && !standby
            && !demoTrafficMode
    }

    /// Whether the Stratux is ACTUALLY SUPPLYING TRAFFIC right now — the gate the internet poller must
    /// stand down for.
    ///
    /// ⚠️ This used to be `stratuxTrafficActive`, which is a PREFERENCE ("I own a Stratux") ANDed with
    /// foreground and standby. It says nothing about whether the receiver is connected. So a pilot who
    /// had ever switched the link on in Settings — most of this app's users — had the internet feed
    /// permanently suppressed the moment the app came to the foreground, whether or not the Stratux was
    /// powered on, in range, or connected. On cell data, away from the aircraft or with the receiver off,
    /// they got NO traffic from either source and no explanation: the layer was on, the pill said the
    /// feed was fine, and the sky was empty.
    ///
    /// The same mistake was already fixed once for OWNSHIP (`trustedStratuxOwnship` — keying on
    /// `coordinate != nil` drew a dropped link as authoritative). This is that bug in the traffic path:
    /// require a link that is CONNECTED, not merely wanted. `stratuxStatus` is published by the service
    /// itself, so a dropped socket falls back to the internet feed within a poll rather than never.
    private var stratuxTrafficSupplying: Bool {
        guard stratuxTrafficActive else { return false }
        if stratuxStatus == .connected { return true }
        // ⚠️ `.connected` is announced on the FIRST MESSAGE the traffic socket delivers, and that socket
        // is PUSH-only — so a perfectly healthy receiver with an empty sky never reaches it, and would be
        // classified as not supplying for the whole flight. The GPS poll is the independent proof that
        // the receiver is present and answering: it is a request/response loop that runs regardless of
        // traffic. A fresh Stratux fix therefore means "the link is up", empty sky or not.
        if let at = stratuxGPSAt, Date().timeIntervalSince(at) <= Self.stratuxOwnshipMaxAge * 4 { return true }
        return false
    }
    /// Whether the Stratux link should be streaming traffic/GPS now: whenever it's enabled, the app
    /// is foregrounded, and standby is off — independent of the input source and of a running
    /// session (audio still requires picking the source + Start; see `beginCapture`). `!standby`
    /// is explicit because standby's whole point is stopping battery drain, and without `isRunning`
    /// in this predicate nothing else would stop the link there.
    private var stratuxTrafficActive: Bool { stratuxEnabled && scenePhaseActive && !standby }
    /// Either traffic provider is feeding the corrector/UI right now.
    private var trafficActive: Bool { adsbActive || stratuxTrafficActive }

    /// What the online-traffic layer is ACTUALLY doing — the pill's text, and the answer to "why do I
    /// see no aircraft?".
    ///
    /// ⚠️ The pill used to infer this from `aircraftUpdatedAt == nil` alone, which conflated two
    /// opposite states: a poller that is fetching, and a poller that is **not running at all**
    /// (`ADSBStatus.idle` — its initial value and what `stop()` publishes). A pilot in standby, or
    /// with the layer suppressed, watched a spinner promise data that was never coming. Distinguish
    /// them, and say what to DO about it.
    var trafficFeed: TrafficFeedState {
        // The pill answers "why do I see no aircraft?", so it must be told whether Stratux is SUPPLYING,
        // not whether it is switched on — otherwise it reports "Stratux traffic" over an empty sky.
        Self.trafficFeed(enabled: adsbStreamingEnabled, stratuxEnabled: stratuxTrafficSupplying,
                         standby: standby, foreground: scenePhaseActive, status: adsbStatus,
                         hasCenter: lastADSBCenter != nil, updatedAt: aircraftUpdatedAt,
                         aircraftCount: aircraft.count, hasPolledOnce: adsbHasPolledOnce)
    }

    /// Pure decision table behind `trafficFeed`, so every branch is unit-tested without a live model.
    /// Order matters: a reason the pilot can ACT on (standby, background, off) outranks a transient.
    /// `nonisolated` because it touches no model state — only its arguments.
    nonisolated static func trafficFeed(enabled: Bool, stratuxEnabled: Bool, standby: Bool, foreground: Bool,
                            status: ADSBStatus, hasCenter: Bool, updatedAt: Date?,
                            aircraftCount: Int, hasPolledOnce: Bool = false) -> TrafficFeedState {
        guard enabled else { return .off }
        if stratuxEnabled { return .stratux }
        if standby { return .paused("Traffic paused — Standby is on") }
        if !foreground { return .paused("Traffic paused — app in the background") }
        if case .error(let why) = status { return .failed(why) }
        // Running, but nothing to poll around: no fix, no typed airport, no settled map camera.
        if !hasCenter { return .waitingForCenter }
        if updatedAt == nil {
            // ⚠️ `.idle` is ALSO the status during the very first poll — the service only reports `.ok`
            // once bytes have arrived — so treating idle as "not running" told the pilot to toggle the
            // layer while a perfectly healthy first fetch was in flight. Only a feed that has been
            // given a real chance and still never reported counts as idle, which the caller signals
            // with `hasPolledOnce`. Until then this is ordinary loading.
            if case .idle = status, !hasPolledOnce { return .loading }
            if case .idle = status { return .idleUnexpected }
            return .loading
        }
        return aircraftCount == 0 ? .liveEmpty : .liveWithAircraft
    }

    /// Reconcile BOTH traffic providers with the current state (at most one streams — an enabled
    /// Stratux link outranks the internet poller). Call on every transition (start/stop, source
    /// change, link toggle, standby, scene phase).
    func syncTraffic() { syncADSB(); syncStratux() }

    /// Reconcile the adsb.lol poller (single edge-triggered call). Polls only while online ADS-B
    /// is ON, the Stratux link is not streaming, a live session is running, and the app is foregrounded.
    func syncADSB() {
        // Center on the AIRCRAFT (present position) so traffic follows you in flight; else the typed
        // airport context; else the MAP CAMERA CENTER. The last fallback is what makes the feed work at
        // all before a GPS fix, on the ground, or in the simulator: without it a nil center took the
        // poller's `center != nil` guard down the stop() branch and nothing was ever fetched — the map
        // sat on "Loading traffic…" forever. With it, traffic loads around whatever the pilot is looking
        // at, then re-centers on ownship once a fix arrives.
        let center = presentPosition ?? facilityCoordinate() ?? lastMapCamera?.center
        lastADSBCenter = center
        let active = adsbActive
        let service = adsbService
        Task { await service?.sync(center: center, enabled: active) }
    }

    private var lastADSBCenter: Coord?
    /// True once the ADS-B service has reported ANY status back (ok or error) — i.e. a poll has been
    /// attempted. Distinguishes "the first fetch is in flight" from "the poller is not running", which
    /// share `ADSBStatus.idle` and must NOT share a pill.
    private var adsbHasPolledOnce = false
    /// Re-center the ADS-B poll once the aircraft has flown far enough that traffic ahead would leave the
    /// ~30 NM radius — throttled to ~10 NM so a moving fix doesn't thrash the poller's contact list.
    func recenterADSBIfMoved() {
        guard adsbActive, let pos = presentPosition else { return }
        if let last = lastADSBCenter, Geo.nmBetween(last, pos) <= 10 { return }
        syncADSB()
    }

    /// Re-center the ADS-B poll on a MAP PAN — but only while there is no GPS fix to follow, so panning
    /// the chart before departure updates the polled area while an in-flight fix still owns the center.
    /// Throttled like recenterADSBIfMoved. Called when the map's visible region settles.
    func recenterADSBForMap() {
        guard adsbActive, presentPosition == nil, let center = lastMapCamera?.center else { return }
        if let last = lastADSBCenter, Geo.nmBetween(last, center) <= 10 { return }
        syncADSB()
    }

    /// Reconcile the precipitation-radar fetcher: refresh while the layer is on, foregrounded, and not
    /// thermally throttled (a network + GPU tile layer — pause it when hot, like the other net overlays).
    func syncRadar() { rainViewer.setEnabled(showWxRadar && scenePhaseActive && !thermalSerious) }
    /// Same three-condition reconcile as the radar. The wind fetch is event-driven rather than polled, but
    /// it still must not run in the background or while the device is hot.
    ///
    /// ⚠️ IT ALSO RUNS WITH THE WIND LAYER SWITCHED OFF, when a storm alert needs it. See
    /// `stormAlertNeedsWind`: the overflight clearance rule is a wind rule, and `showWindAloft` defaults
    /// OFF, so gating the fetch on the overlay alone left the rule switched off for every pilot who never
    /// opened the layers menu. Fetching does NOT draw anything — the particle layer is gated separately on
    /// `showWindAloft` in the map hosts — so this adds data, not clutter.
    func syncWind() {
        let wanted = showWindAloft || stormAlertNeedsWind
        windAloft.setEnabled(wanted && scenePhaseActive && !thermalSerious)
    }

    /// Whether the storm alert needs a wind field of its own right now.
    ///
    /// Gated on a LIVE CELL as well as a live toggle, so a flight with no convection anywhere near it
    /// never downloads a GFS field: the wind is fetched when there is a storm whose top the clearance rule
    /// might have something to say about, and not otherwise. When the last cell leaves, the fetch stops
    /// but the field is KEPT (`WindAloftService.setEnabled` retains it), so the next cell to appear is
    /// judged against the wind already in hand rather than against the floor while a download runs.
    private var stormAlertNeedsWind: Bool {
        (convectiveAlertsEnabled && !convectiveCells.isEmpty)
            || (radarStormCellsEnabled && !radarCells.isEmpty)
    }

    /// Reconcile the Stratux link (traffic WebSocket + GPS poll). Streams whenever the link is
    /// enabled and the app is foregrounded (standby off) — no session or source selection required.
    func syncStratux() {
        let active = stratuxTrafficActive
        let host = stratuxHost
        let service = stratuxService
        Task { await service?.sync(host: host, enabled: active) }
    }

    // MARK: NASA EONET natural hazards

    /// Whether the EONET poller should run now: hazard awareness is ON, and there is somewhere for
    /// it to matter — a live map showing the layer, the full-screen route map, or a filed plan
    /// (route alerts). Foreground-only and paused under thermal pressure (the map is paused there
    /// anyway). Everything is gated on `showHazards` so a pilot who never opts in never generates
    /// NASA traffic.
    private var eonetActive: Bool {
        // The home map is always live in the foreground now (an FAA raster replaces the base rather than
        // blanking, and Apple-only layers render the base), so there is always a map to plot hazards on —
        // the old `mapBackgroundEnabled` clause silently disabled the poller once background defaulted off.
        scenePhaseActive && !thermalSerious && showHazards
    }

    /// Reconcile the EONET poller (single edge-triggered call — see `EONETService.sync`). In
    /// `--demo-hazards` screenshot mode the poller is held off so the seeded snapshot survives.
    func syncEONET() {
        let active = eonetActive && !demoHazardsMode
        let service = eonetService
        Task { await service?.sync(enabled: active) }
    }

    /// Poll the live FAA TFR feed while the layer is on + there's a foregrounded map to show it on.
    private var tfrActive: Bool {
        // Same as eonetActive — gate on opt-in + foreground, not the (now decoupled) background toggle.
        scenePhaseActive && !thermalSerious && showTFRs
    }
    // MARK: Convective SIGMET storm-penetration alert

    /// Foreground-only and paused under thermal pressure, like the other pollers — but gated on an
    /// opt-in that is ON by default (see `convectiveAlertsEnabled`). The payload is ~4 KB for all of
    /// CONUS, so the 5-minute cadence costs almost nothing next to the radar tiles.
    private var convectiveActive: Bool {
        scenePhaseActive && !thermalSerious && convectiveAlertsEnabled && !demoStormMode
    }

    func syncConvective() {
        let active = convectiveActive
        let show = convectiveAlertsEnabled && !demoStormMode
        let service = convectiveService
        Task {
            // A hot device does not poll, but the reports it saved still warn until they expire.
            if show { await service?.showSaved() }
            await service?.sync(enabled: active)
        }
    }

    /// Foreground-only and thermally gated like the rest. Unlike them it also needs a POSITION to do
    /// anything at all — the service reports `.needsPosition` rather than looking broken.
    private var radarCellsActive: Bool {
        scenePhaseActive && !thermalSerious && radarStormCellsEnabled && !demoStormMode
    }

    func syncRadarCells() {
        let active = radarCellsActive
        let service = radarCellService
        let here = active ? presentPosition : nil
        lastRadarCellCenter = here         // nil too, so the next fix is handed over at once
        Task {
            await service?.setCenter(here)
            await service?.sync(enabled: active)
        }
        // Every edge that reconciles the echo-top poller (launch, foreground/background, thermal, plan)
        // is also an edge for the rain nowcast, so it rides along rather than adding a call at each site.
        syncRainNowcast()
    }

    private var rainNowcastActive: Bool {
        scenePhaseActive && !thermalSerious && rainNowcastEnabled && !demoStormMode
            && presentPosition != nil && !rainTooFast
    }

    private var rainTooFast: Bool { movingLikeAFlight }

    private var movingLikeAFlight: Bool {
        Self.isTooFastForRainBanner(         // lastFix: losing GPS in cruise is not slowing down
            groundSpeedKt: gpsReadout.groundSpeedKt)
    }

    /// A parked receiver often reports no speed, so none counts as slow.
    nonisolated static func isTooFastForRainBanner(groundSpeedKt: Double?) -> Bool {
        (groundSpeedKt ?? 0) > rainBannerMaxGroundSpeedKt
    }

    func syncRainNowcast() {
        let active = rainNowcastActive
        rainNowcastPolling = active
        // Nothing refreshes a paused answer, so it does not stay up.
        if !active, ownshipRainNowcast != nil { ownshipRainNowcast = nil }
        if rainTooFast, rainBannerDismissed { rainBannerDismissed = false }   // the next stop is a new place
        let service = rainNowcastService
        let here = active ? presentPosition : nil
        lastRainNowcastCenter = here
        Task {
            await service?.setOwnship(here)
            await service?.sync(enabled: active)
        }
    }

    /// Keep the nowcast's ownship current. Finer than the echo-top edge: the answer is about THIS spot.
    private func maybeRecentreRainNowcast() {
        // Speeding up, slowing down, or gaining or losing the position starts or stops the poll.
        guard rainNowcastActive == rainNowcastPolling else { syncRainNowcast(); return }
        guard rainNowcastPolling, let here = presentPosition else { return }
        if let last = lastRainNowcastCenter,
           Geo.nmBetween(last, here) < Self.rainNowcastRecentreNm { return }
        lastRainNowcastCenter = here
        let service = rainNowcastService
        Task { await service?.setOwnship(here) }
    }

    /// The next hour at any point (card requests). Answered from cached radar when possible.
    func rainNowcast(at coord: Coord) async -> RainNowcast.Result {
        guard rainNowcastEnabled, let service = rainNowcastService else {
            return .unavailable("Rain nowcast is off (Map layers)")
        }
        return await service.nowcast(at: coord)
    }

    private func applyOwnshipRainNowcast(_ result: RainNowcast.Result) {
        guard rainNowcastPolling else { return }   // one that was in flight when the poll stopped
        // A receiver that goes silent sends no edge, so the lost position is noticed here.
        guard rainNowcastActive else { syncRainNowcast(); return }
        ownshipRainNowcast = result
        if Self.rearmsRainBanner(result) { rainBannerDismissed = false }   // for the next shower
    }

    /// Only a forecast that no longer calls for a start ends a dismissal. A failed fetch says nothing and
    /// has no samples; a dry forecast that runs into a coverage gap has them.
    nonisolated static func rearmsRainBanner(_ result: RainNowcast.Result) -> Bool {
        switch result.status {
        case .rainingNow, .noneNextHour: return true
        case .starts: return false
        case .unavailable: return !result.samples.isEmpty
        }
    }

    /// What the console banner shows: a start inside the lead time, not dismissed, and never on top of
    /// a storm warning, which is the advisory with a deadline.
    var rainNowcastBanner: RainNowcast.Result? {
        guard rainNowcastActive, !rainBannerDismissed, convectiveThreats.isEmpty,
              let r = ownshipRainNowcast,
              RainNowcast.banner(r, now: Date(), leadMin: Self.rainBannerLeadMin) != nil else { return nil }
        return r                                   // the banner restates it each minute
    }

    func dismissRainBanner() { rainBannerDismissed = true }

    /// Open the dropped-point card at the aircraft, whose Weather section carries the full hour.
    func openOwnshipRainCard() {
        guard let here = presentPosition else { return }
        let obj = IdentifiedObject(kind: .userPoint, ident: UserPoint.token(here), coord: here, onRoute: false)
        widgetStore.mapProbe = MapProbeResult(id: "rain-\(UUID().uuidString)", objects: [obj])
    }

    /// Hand the MRMS poller the ownship position when the aircraft has moved enough to matter. The
    /// service decides for itself whether that is far enough to re-window; this only keeps the main
    /// actor from awaiting an actor hop on every GPS tick.
    private func maybeRecentreRadarCells() {
        maybeRecentreRainNowcast()
        guard radarCellsActive, let here = presentPosition else { return }
        if let last = lastRadarCellCenter,
           Geo.nmBetween(last, here) < Self.radarCellRecentreNm { return }
        lastRadarCellCenter = here
        let service = radarCellService
        Task { await service?.setCenter(here) }
    }

    /// A new bulletin snapshot: mirror it and re-run the projection. Internal so a test can hand it one.
    func applyConvective(_ cells: [ConvectiveCell], snapshotAt: Date) {
        convectiveCells = cells
        convectiveUpdatedAt = snapshotAt == .distantPast ? nil : snapshotAt
        // Bound the dismiss set against the live feed (rule 3 — no unbounded growth): once a bulletin
        // has left the feed its dismissal is moot, and keyed on issue time these keys are never reused,
        // so nothing would ever have removed them over a five-hour flight. Pruning also fails the safe
        // way — a bulletin that drops out and returns alerts again rather than staying silently muted.
        pruneConvectiveDismissals()
        refreshConvectiveAlert()
    }

    /// A new radar frame: mirror it and re-run the projection. Internal so a test can hand it one.
    func applyRadarCells(_ cells: [ConvectiveCell], frameAt: Date) {
        radarCells = cells
        radarCellsUpdatedAt = frameAt == .distantPast ? nil : frameAt
        pruneConvectiveDismissals()
        refreshConvectiveAlert()
    }

    /// Bound the dismiss set against BOTH live sources (rule 3 — no unbounded growth).
    ///
    /// ⚠️ IT HAS TO SEE BOTH, OR IT DELETES THE OTHER ONE'S DISMISSALS. Pruning against the bulletin
    /// snapshot alone would drop every radar-cell key on the next bulletin refresh, un-muting a storm
    /// the pilot had just cleared — and vice versa. Pruning still fails the safe way: a cell that
    /// leaves the feed and comes back alerts again rather than staying silently muted.
    private func pruneConvectiveDismissals() {
        guard !convectiveDismissed.isEmpty else { return }
        var live = Set(convectiveCells.map(\.dismissKey))
        live.formUnion(radarCells.map(\.dismissKey))
        convectiveDismissed = convectiveDismissed.filter { live.contains($0.key) }
    }

    /// Recompute the storm-penetration banner OFF the main actor, epoch-guarded like
    /// `refreshHazardAlert` so a superseded recompute landing late is dropped.
    ///
    /// The position is `presentPosition`, the point the map draws, so a storm warning goes on from the last
    /// known position when GPS stops. The altitude, track and ground speed come from the same readout,
    /// and any of them may be nil — `ConvectiveAlert` treats a missing altitude as "could be in it"
    /// rather than as a clearance, and a missing track as "no projection, test where I am".
    func refreshConvectiveAlert() {
        convectiveEpoch += 1
        let epoch = convectiveEpoch
        // Both sources feed one banner. Either toggle alone is enough to produce an alert, so the gate
        // is "is anything switched on and did it find anything", not "is the bulletin feed populated".
        let bulletins = convectiveAlertsEnabled ? convectiveCells : []
        let radar = radarStormCellsEnabled ? radarCells : []
        // Reconcile the wind fetch from here rather than from each of the half-dozen callers: every path
        // that changes the cell list, either toggle, the scene phase or the ownship position already lands
        // in this function, so the field the clearance rule needs is asked for exactly when there is a
        // storm to measure. `setEnabled` is a guarded no-op when nothing actually moved.
        syncWind()
        let own = convectiveOwnship()
        lastConvectiveCenter = own?.position       // nil too, so the warning comes back with the position
        guard !bulletins.isEmpty || !radar.isEmpty else {
            convectiveThreats = []; convectiveDrawCells = []; convectiveCut = 0; return
        }
        let dismissed = convectiveDismissed
        let now = Date()
        // Sendable snapshot, or nil. Read on the main actor BEFORE the hop, like every other input here;
        // nil (no run, or one too far from now to describe this flight) means the clearance rule falls
        // back to its floor, which is what this alert did before the rule existed.
        let winds = windAloft.freshFieldSet
        Task.detached(priority: .utility) { [weak self] in
            // Merge INSIDE the detached task: the pairwise outline comparison is the expensive part of
            // this whole path and has no business on the main actor. Dismissals are applied after the
            // merge, because a merged cell's key is the surviving identity's — a pilot who dismissed
            // "Convective SIGMET 7C" should not have it reappear because a radar cell joined it.
            // Reports and radar compete for the same places by distance, so a radar storm overhead is kept.
            let picked = ConvectiveFeed.nearest(bulletins + radar, to: own?.position)
            let merged = ConvectiveCellMerge.merge(picked.kept, now: now) { Self.topWindKt($0, winds: winds) }
            // No position means nothing to warn against. The storms are still there, so they stay drawn.
            let threats = own.map { o in
                ConvectiveAlert.ranked(cells: merged, ownship: o, now: now, dismissed: dismissed) {
                    Self.topWindKt($0, winds: winds)
                }
            } ?? []
            // All of `merged`: the map keeps drawing a dismissed cell. See `convectiveDrawCells`.
            let drawn = Self.heldAfterExpiry(merged, now: now)
            Task { @MainActor in
                self?.applyConvectiveThreats(threats, cells: drawn, cut: picked.cut, at: now, epoch: epoch)
            }
        }
    }

    /// Stop moving a storm once it is too old for the alert to reason about.
    ///
    /// It stays on the map, where its last valid motion put it, because taking it off would look like
    /// clear air. But a vector hours old says nothing about now, and following it drew a 45 kt cell
    /// 135 NM from anywhere it was ever reported. The feed note on the map gives the age.
    nonisolated static func heldAfterExpiry(_ cells: [ConvectiveCell], now: Date) -> [ConvectiveCell] {
        cells.prefix(ConvectiveAlert.maxCells * 2).map { cell in
            guard isPastAlerting(cell, now: now) else { return cell }
            var held = cell
            let limit = cell.validUntil.addingTimeInterval(ConvectiveAlert.expiredGraceMinutes * 60)
            held.polygon = ConvectiveAlert.advance(
                Array(cell.polygon.prefix(ConvectiveAlert.maxVertices)), of: cell,
                byMinutes: max(0, limit.timeIntervalSince(cell.observedAt) / 60))
            held.movingFromDeg = nil
            held.motionKt = nil
            return held
        }
    }

    /// Too long expired for `ConvectiveAlert` to warn about.
    nonisolated static func isPastAlerting(_ cell: ConvectiveCell, now: Date) -> Bool {
        now.timeIntervalSince(cell.validUntil) > ConvectiveAlert.expiredGraceMinutes * 60
    }

    // MARK: What the map says about its hazard feeds

    /// One line for a hazard feed the map cannot vouch for, or nil when it is current. An empty layer
    /// looks the same whether there is nothing out there or nothing arrived; this tells them apart.
    /// Keyed on the last success as well as on failure: a paused feed reports no error at all.
    nonisolated static func hazardFeedNote(_ name: String, state: HazardFeedState, updatedAt: Date?,
                                           refresh: TimeInterval, now: Date) -> String? {
        switch state {
        case .failed, .partial:
            return state.note(name, now: now)
        case .idle, .ok, .loading:
            guard let updatedAt else { return state.note(name, now: now) ?? "\(name) not loaded yet" }
            guard now.timeIntervalSince(updatedAt) >= refresh * 2 else { return nil }
            return "\(name) from \(HazardFeedState.ageText(updatedAt, now: now)) ago"
        }
    }

    /// The notes for every hazard layer that is on, for the map's status pill.
    func hazardFeedNotes(now: Date = Date()) -> [String] {
        [tfrFeedNote(now: now)].compactMap { $0 } + stormFeedNotes(now: now)
    }

    /// The TFR half of `hazardFeedNotes`, for the line under the TFR switch.
    func tfrFeedNote(now: Date = Date()) -> String? {
        guard showTFRs else { return nil }
        return Self.hazardFeedNote("TFRs", state: tfrStatus.state, updatedAt: tfrsUpdatedAt,
                                   refresh: 30 * 60, now: now)
    }

    /// The storm half of `hazardFeedNotes`, for the lines under the storm switches.
    func stormFeedNotes(now: Date = Date()) -> [String] {
        var out: [String?] = []
        if convectiveAlertsEnabled {
            out.append(Self.hazardFeedNote("Storm reports", state: convectiveStatus,
                                           updatedAt: convectiveUpdatedAt, refresh: 5 * 60, now: now))
            out.append(Self.stormCutNote(convectiveCut))
        }
        if radarStormCellsEnabled { out.append(radarCellNote(now: now)) }
        return out.compactMap { $0 }
    }

    /// "12 more storm reports not shown", or nil when every report was used.
    nonisolated static func stormCutNote(_ cut: Int) -> String? {
        cut > 0 ? "\(cut) more storm report\(cut == 1 ? "" : "s") not shown" : nil
    }

    private func radarCellNote(now: Date) -> String? {
        let name = "Radar storm cells"
        if radarCellStatus == .needsPosition, radarCellsUpdatedAt == nil { return "\(name) need your position" }
        var state = HazardFeedState.ok
        if case .error(let why) = radarCellStatus { state = .failed(since: radarCellsUpdatedAt, reason: why) }
        // Dated by the radar frame, which is already a few minutes old when it is published.
        return Self.hazardFeedNote(name, state: state, updatedAt: radarCellsUpdatedAt,
                                   refresh: 7.5 * 60, now: now)
    }

    /// One assignment for all three, on purpose: the banner, the outlines and the instant the outlines
    /// are advanced to come out of a single pass and land together, so no render can catch the map
    /// emphasising one storm while the banner names another.
    ///
    /// `threats` is every warning, not only the four the banner carries, so that one which moves up into the
    /// banner later was already part of the first signal.
    @MainActor private func applyConvectiveThreats(_ threats: [ConvectiveThreat], cells: [ConvectiveCell],
                                        cut: Int, at: Date, epoch: Int) {
        guard convectiveEpoch == epoch else { return }   // a newer recompute/clear won
        convectiveThreats = ConvectiveAlert.forBanner(threats)
        convectiveDrawCells = cells
        convectiveDrawAt = at
        if convectiveCut != cut { convectiveCut = cut }
        announceNewStorm(threats, now: at)
    }

    /// Signal a warning the pilot has not been told about. Only with the app on screen: behind another app
    /// there is no banner to look at, and the signal would be spent on nobody.
    @MainActor private func announceNewStorm(_ threats: [ConvectiveThreat], now: Date) {
        guard scenePhaseActive,
              let new = stormAnnouncer.newWarning(in: threats, live: convectiveCells + radarCells, now: now) else { return }
        stormSignal(ConvectiveAlertText.spoken(new))
    }

    /// The projection is a function of time as well as position, so it rides the ownship movement edge
    /// the same way the hazard corridor does — just at a shorter interval.
    private func maybeRefreshConvectiveForMovement() {
        guard convectiveAlertsEnabled || radarStormCellsEnabled, let here = presentPosition else { return }
        if let last = lastConvectiveCenter,
           Geo.nmBetween(last, here) < Self.convectiveRecomputeNm { return }
        lastConvectiveCenter = here
        refreshConvectiveAlert()
    }

    /// X on the storm banner: silence the one warning the banner named, by id AND issue time, so the next
    /// issuance of the same series number still alerts. The others were only "+2 more", so the next of them
    /// takes the banner. The recompute bumps the epoch, so one in flight that captured the pre-dismiss set
    /// cannot land and republish what was just cleared.
    func dismissConvectiveAlert() {
        guard let named = convectiveThreats.first else { return }
        let key = named.cell.dismissKey
        if convectiveDismissed[key] != .penetration { convectiveDismissed[key] = named.kind }
        convectiveThreats.removeFirst()
        refreshConvectiveAlert()
    }

    /// The ownship state the storm alert reasons from, or nil when there is no position to reason about.
    private func convectiveOwnship() -> ConvectiveOwnship? {
        guard let here = presentPosition else { return nil }
        // When GPS drops out short of a storm, or a fix comes without a track, the last known one is still the
        // best guess at what is ahead. Dropping it would end the warning. The storm banner says an old position is.
        // Not one from hours ago: the storms answer before GPS does, and would warn about yesterday's place.
        let r = gpsReadout
        if r.isLastKnown, let at = r.at, gpsClock().timeIntervalSince(at) > gpsAlertPolicy.config.lossMaxS { return nil }
        return ConvectiveOwnship(position: here, altitudeFtMSL: r.altitudeFtMSL,
                                 trackDeg: r.trackDeg, groundSpeedKt: r.groundSpeedKt)
    }

    /// The wind at one cell's own top, which is the only wind AIM 7-1-28's overflight rule asks about.
    ///
    /// Sampled at the centroid of the polygon as OBSERVED rather than as advanced: a wind field varies
    /// over hundreds of miles and twenty minutes of storm drift is tens, so advancing it first would be
    /// arithmetic without a difference. nil only ever means the floor.
    ///
    /// `nonisolated static` so the off-main recompute and the on-demand single-cell verdict below can
    /// share one definition. Two copies of this would be two clearance rules.
    nonisolated static func topWindKt(_ cell: ConvectiveCell, winds: WindFieldSet?) -> Double? {
        guard let tops = cell.topsFtMSL, let winds else { return nil }
        let c = cell.centroid
        return winds.windAt(lat: c.lat, lon: c.lon, altitudeFtMSL: tops)?.kts
    }

    /// What the alert concludes about ONE cell — the verdict on the tapped-cell card.
    ///
    /// The banner's own list is consulted first, so a cell a pilot can see named up there gets the
    /// identical record, down to the minute it quotes.
    ///
    /// ⚠️ THE FALLBACK IS NOT REDUNDANT. `ConvectiveAlert.threats` returns only the `maxThreats` most
    /// urgent cells, because a banner cannot carry more; the map draws up to `maxCells`. In a squall
    /// line the fifth threatening cell is therefore drawn with no record on the banner, and a card that
    /// read "no warning raised" over a cell the projected track penetrates would be the worst sentence
    /// in this app. So the alert is re-run for that cell alone — one polygon against one projected
    /// track, the same geometry and the same wind rule, with no cap in the way.
    ///
    /// Returns nil when the alert genuinely raises nothing, and when there is no position to reason
    /// from — which the card must say differently, and does.
    func convectiveThreat(for cell: ConvectiveCell) -> ConvectiveThreat? {
        if let t = convectiveThreats.first(where: { $0.cell.id == cell.id }) { return t }
        guard let own = convectiveOwnship() else { return nil }
        let winds = windAloft.freshFieldSet
        return ConvectiveAlert.threat(cell: cell, ownship: own, now: Date(),
                                      topWindKt: Self.topWindKt(cell, winds: winds))
    }

    /// The warning the pilot silenced for this exact bulletin, or nil when there is none, or when what the
    /// storm warns of now (`threat`) is worse and is back on the banner.
    ///
    /// The map keeps drawing a dismissed cell (see `convectiveDrawCells`), so the card has to be able
    /// to tell the pilot which of the two silences they are looking at: a cell the alert raised nothing
    /// about, or one it raised and they switched off.
    func convectiveDismissal(of cell: ConvectiveCell, threat: ConvectiveThreat?) -> ConvectiveThreat.Kind? {
        guard let closed = convectiveDismissed[cell.dismissKey] else { return nil }
        guard let threat else { return closed }
        return ConvectiveAlert.isSilenced(threat.kind, by: closed) ? closed : nil
    }

    /// Undo one dismissal, from the tapped-cell card.
    ///
    /// Dismissal was a one-way door before this: the keys are only ever pruned when the bulletin leaves
    /// the feed, so an X hit by accident — on a storm, on a touchscreen, in turbulence — silenced that
    /// issuance for the rest of the flight with nothing anywhere offering it back. The card is where it
    /// can be offered, because the card is reached by tapping the outline the dismissal left behind.
    func restoreConvectiveAlert(_ cell: ConvectiveCell) {
        guard convectiveDismissed.removeValue(forKey: cell.dismissKey) != nil else { return }
        refreshConvectiveAlert()
    }

    func syncTFRs() {
        let active = tfrActive
        let show = showTFRs
        let service = tfrService
        Task {
            // A hot device does not poll, but the set it saved is still worth drawing.
            if show { await service?.showSaved() }
            await service?.sync(enabled: active)
        }
    }

    /// EONET published a snapshot: mirror it into the UI state. The map hosts observe
    /// `hazardEvents` and diff their overlays; `hazardsUpdatedAt` drives the staleness note.
    /// Unlike traffic, a late callback is harmless — hazards are context, not corrector input.
    /// Internal so a test can hand it a snapshot.
    func applyHazards(_ events: [EONETEvent], snapshotAt: Date) {
        hazardEvents = events
        hazardsUpdatedAt = snapshotAt == .distantPast ? nil : snapshotAt
        refreshHazardAlert()
    }

    /// Recompute the route/vicinity hazard banner OFF the main actor (the corridor math scans
    /// events × route segments and the route resolve hits SQLite), epoch-guarded like
    /// `syncGrounding` so a superseded recompute that lands late is dropped.
    func refreshHazardAlert() {
        hazardAlertEpoch += 1
        let epoch = hazardAlertEpoch
        guard showHazards, !hazardEvents.isEmpty else { hazardAlert = nil; return }
        let events = hazardEvents
        let ownship: Coord? = presentPosition   // fresh Stratux, else the device, else the last known
        lastHazardAlertCenter = ownship         // nil too, so the check is redone when the position returns
        let dismissed = hazardDismissedIDs
        let planRoute = flightPlan?.fullRoute ?? []
        Task.detached(priority: .utility) { [weak self] in
            let route = planRoute.isEmpty ? [] : RouteResolver.resolve(planRoute).points.map(\.coord)
            let alert = HazardCorridor.alert(events: events, route: route, ownship: ownship)
            let filtered = HazardAlert(
                routeHits: alert.routeHits.filter { !dismissed.contains($0.eventID) },
                vicinityHits: alert.vicinityHits.filter { !dismissed.contains($0.eventID) })
            // Publish on main (AppModel is not actor-isolated) — same hop as the service callbacks.
            Task { @MainActor in self?.applyHazardAlert(filtered, epoch: epoch) }
        }
    }

    private func applyHazardAlert(_ alert: HazardAlert, epoch: Int) {
        guard hazardAlertEpoch == epoch else { return }   // a newer recompute/clear won
        hazardAlert = alert.isEmpty ? nil : alert
    }

    /// X on the hazard banner: silence exactly these events until the plan changes (a NEW nearby
    /// event still alerts — only what the pilot has seen is muted). Bumps the epoch so an in-flight
    /// `refreshHazardAlert` (which captured the pre-dismiss `hazardDismissedIDs`) can't land and
    /// republish the banner we just cleared.
    func dismissHazardAlert() {
        guard let alert = hazardAlert else { return }
        for h in alert.routeHits.prefix(HazardCorridor.maxHits) { hazardDismissedIDs.insert(h.eventID) }
        for h in alert.vicinityHits.prefix(HazardCorridor.maxHits) { hazardDismissedIDs.insert(h.eventID) }
        hazardAlertEpoch += 1
        hazardAlert = nil
    }

    /// "Details" on the hazard banner: open the hits in the tap-to-identify panel (the chooser when
    /// there are several, straight into the card for one) — the same flow as tapping the map.
    func showHazardAlertDetails() {
        guard let alert = hazardAlert else { return }
        var objects: [IdentifiedObject] = []
        for h in (alert.routeHits + alert.vicinityHits).prefix(HazardCorridor.maxHits) {
            guard let ev = hazardEvents.first(where: { $0.id == h.eventID }) else { continue }
            objects.append(IdentifiedObject(kind: .hazard, ident: ev.title, coord: ev.point,
                                            onRoute: false, hazard: ev))
        }
        guard !objects.isEmpty else { return }
        widgetStore.mapProbe = MapProbeResult(id: "hazard-\(UUID().uuidString)", objects: objects)
    }

    /// Ownship moved: recompute the vicinity check once it has moved a meaningful distance (a ~1 Hz
    /// GPS fix must not rescan 400 events × the route every tick).
    private func maybeRefreshHazardAlertForMovement() {
        guard showHazards, let here = presentPosition else { return }
        if let last = lastHazardAlertCenter, Geo.nmBetween(last, here) < Self.hazardRecomputeNm { return }
        lastHazardAlertCenter = here
        refreshHazardAlert()
    }

    /// The center for the 30 NM query: the typed airport's coordinate, or nil when blank/unknown (→ no
    /// polling). QW1: no longer defaults to KDFW when blank — pulling Dallas traffic into the correction
    /// prompt of a KBOS (or any) feed injects wrong-facility aircraft, the same wrong-airport bias QW1
    /// removed from the decoder prompt. Device GPS will sit ahead of this later.
    private func facilityCoordinate() -> Coord? {
        airport.isEmpty ? nil : AirportCoordinates.coordinate(icao: airport)
    }

    // MARK: GPS-vicinity grounding (in-cockpit feeds)

    /// Ownship position for vicinity grounding: the Stratux GPS fix (from the always-on Stratux link,
    /// so it's available for a mic/USB session too, not just the Stratux audio source). nil when there's
    /// no usable fix. Device CLLocation is the natural follow-up here for a phone-mic-only cockpit setup.
    private func groundingCoordinate() -> Coord? {
        // Fresh Stratux, else the device, else the last known: which airports are near does not change in minutes.
        presentPosition
    }

    /// Re-resolve the surrounding-vicinity corrector grounding and push it into the running session —
    /// the in-cockpit analogue of `syncTraffic`. HARD (deterministic SlotSnap) grounds on the single
    /// nearest airport within the terminal-area radius; SOFT (LLM/Whisper procedures union) spans the
    /// whole vicinity. Only for a running in-cockpit (GPS) session; the LiveATC feed keeps its typed
    /// airport and replay has no location, so both CLEAR any vicinity grounding here. Deduped by ownship
    /// movement (a 1 Hz fix doesn't rescan the ~90k-ident nav table every tick) and epoch-guarded so a
    /// stale off-main resolve that lands late is dropped. Called on GPS movement, start, and stop.
    func syncGrounding(force: Bool = false) {
        guard session != nil, isRunning, groundingSource?.isInCockpit == true,
              let here = groundingCoordinate() else {
            // Not a running in-cockpit GPS session (or no fix yet) → drop any vicinity grounding so the
            // typed path (LiveATC) / no-grounding (replay / GPS-less) governs, and re-arm the dedup.
            if lastGroundingCenter != nil {
                lastGroundingCenter = nil
                groundingEpoch += 1
                session?.clearGroundingAirports()
            }
            return
        }
        // Only rescan once ownship has moved a meaningful distance (or on a forced resync at start).
        if !force, let last = lastGroundingCenter, Geo.nmBetween(last, here) < Self.groundingRecomputeNm {
            return
        }
        lastGroundingCenter = here
        groundingEpoch += 1
        let epoch = groundingEpoch
        let store = groundingStore
        // Resolve OFF the main actor — `nearbyRanked` scans the whole nav table + hits CIFP sqlite.
        Task.detached(priority: .utility) {
            let ranked = await store.nearbyRanked(lat: here.lat, lon: here.lon,
                                                  radiusNm: Self.vicinityRadiusNm,
                                                  limit: Self.vicinityAirportCap)
            await MainActor.run { [weak self] in
                guard let self, self.groundingEpoch == epoch else { return }   // a newer resolve/clear won
                let soft = ranked.map(\.data)
                // HARD grounding only when the nearest airport is close enough to be operationally
                // relevant (terminal area) — beyond that we're en route and a deterministic runway/freq
                // snap to an overflown field would only widen the false-snap surface. SOFT still spans all.
                let hard = ranked.first.flatMap { $0.distanceNm <= Self.hardGroundingRadiusNm ? $0.data : nil }
                self.session?.setGroundingAirports(hard: hard, soft: soft)
            }
        }
    }

    /// The audio preprocessor preset for the CURRENT source: a lighter touch for the already-compressed
    /// internet feed, the aggressive radio cleanup for clean wideband sources (Stratux/mic/USB/replay).
    /// Measured on a live 8 kHz feed: the aggressive band-pass + spectral gate caused hallucinations +
    /// lower confidence there, while still helping clean audio.
    private func livePreprocessor() -> AudioPreprocessor {
        source == .liveFeed ? AudioPreprocessor.lightCompressed() : AudioPreprocessor(aggressiveRadio: true)
    }

    /// Service published a snapshot: update the UI state and re-inject the corrector block. Guarded
    /// on `adsbActive` so a late callback that lands after a toggle-off / standby / background CLEARS
    /// the carousel + corrector instead of repopulating them (the callback hops the main actor async,
    /// so it can arrive after the synchronous clearTraffic()).
    /// Which provider a traffic snapshot came from. The two publish into ONE sink, so the sink has to
    /// know: while the internet poller owns the feed, the Stratux service's ~2 s empty heartbeat would
    /// otherwise blank the list it just filled, and the aircraft would flicker in and out of existence.
    enum TrafficSource { case internet, stratux }

    /// The provider entitled to write right now. Exactly one, always — a receiver that is actually
    /// supplying wins, else the online poller.
    private var trafficOwner: TrafficSource { stratuxTrafficSupplying ? .stratux : .internet }

    private func applyTraffic(_ list: [Aircraft], snapshotAt: Date, from source: TrafficSource) {
        // A publish from the provider that is NOT the current owner is dropped rather than merged: the
        // two feeds have different identity conventions and different snapshot cadences, and merging
        // them would double-render the same aircraft. Dropping is also what makes the hand-over clean —
        // the moment a Stratux starts supplying, its first snapshot takes the feed.
        // ⚠️ A SEEDED SKY IS NOT OVERWRITTEN. Under `--demo-traffic` this is the one place both
        // feeds converge, so refusing here is enough — and it must refuse rather than fall through,
        // because a publish from a stopping poller carries an EMPTY list and would clear the seed.
        guard !demoTrafficMode else { return }
        guard source == trafficOwner else { return }
        let active = trafficActive
        let shown = active ? list : []
        showTraffic(shown, updatedAt: (active && snapshotAt != .distantPast) ? snapshotAt : nil)
        injectTraffic(from: shown, snapshotAt: active ? snapshotAt : .distantPast)
    }

    /// Inject (or clear) the live-traffic block into the running correction context. Injects ONLY
    /// when streaming is actually desired right now — so a late callback after toggle-off / standby /
    /// background clears instead of re-injecting — and the block carries an absolute `expiry` the
    /// corrector re-checks at read time, so stale traffic is never used.
    private func injectTraffic(from list: [Aircraft], snapshotAt: Date) {
        guard let session else { return }
        guard trafficActive, !list.isEmpty, snapshotAt != .distantPast else {
            session.setTrafficContext(block: "", vocab: [], expiry: .distantPast, epoch: trafficEpoch)
            return
        }
        let (block, vocab) = Self.trafficContext(list)
        session.setTrafficContext(block: block, vocab: vocab,
                                  expiry: snapshotAt.addingTimeInterval(adsbTrustWindow), epoch: trafficEpoch)
    }

    /// Build the "Traffic in range" context block + the callsign/registration vocab the corrector
    /// may snap a misheard token onto. Capped so a busy sector can't bloat the prompt.
    private static func trafficContext(_ list: [Aircraft]) -> (block: String, vocab: [String]) {
        var seen = Set<String>()
        var labels: [String] = []
        for ac in list {
            for term in [ac.callsign, ac.registration] {
                guard let t = term, !t.isEmpty, seen.insert(t).inserted else { continue }
                labels.append(t)
            }
            if labels.count >= 40 { break }
        }
        guard !labels.isEmpty else { return ("", []) }
        // Provider-neutral wording — the same block serves adsb.lol and the Stratux receiver.
        return ("Traffic in range: " + labels.joined(separator: ", ") + ".", labels)
    }

    /// Drop the injected traffic immediately and bump the epoch so any in-flight re-inject loses
    /// (toggle-off / standby / airport-change / background).
    private func clearTraffic() {
        trafficEpoch += 1
        aircraft = []
        aircraftUpdatedAt = nil
        inRangeCallsignKeys = []
        session?.clearTrafficContext(epoch: trafficEpoch)
    }

    /// Respond to app foreground/background transitions. **Backgrounding** (home screen / app switcher)
    /// STOPS capture and releases the audio session, so the app doesn't keep streaming + playing the
    /// live ATC feed (and draining the battery) while it isn't on screen; **foregrounding** resumes
    /// whatever was running. `.inactive` — a transient overlay like Control Center or an incoming call
    /// banner — is ignored so a quick glance doesn't tear the feed down. ADS-B is paused/cleared in the
    /// background either way.
    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            guard !scenePhaseActive else { return }
            scenePhaseActive = true
            // A cycle can roll over while the app is backgrounded, and 0901Z lands mid-flight often
            // enough to matter — so the staleness sweep re-runs on every foreground, not just at launch.
            refreshDataCurrency()
            syncTraffic()
            syncEONET()
            syncTFRs()
            syncConvective()
            syncRadarCells()
            prefetchChartsOnLaunch()        // top up charts around the (possibly moved) position
            if deviceGPSPausedForBackground { deviceGPSPausedForBackground = false; deviceLocation.start() }
            resumeGPSAlerts()
            flightRecorder.setForegrounded(true)   // resume breadcrumb sampling
            syncRadar()                            // resume the weather-radar fetch
            syncWind()                             // and re-evaluate the wind field's staleness
            // Give MapLibre another chance after a render-stall fallback (bounded): clearing the flag republishes
            // → MapHostView re-swaps to the MapLibre map → a fresh createMap re-arms the staggered watchdog.
            // Also REFRESH the retry budget: a new foreground is a fresh chance for cold-launch stalls to heal.
            mapLibreRetriesLeft = Self.mapLibreRetryBudget
            if useMapLibreMap, mapLibreRenderFailed {
                mapLibreRetriesLeft -= 1; mapLibreRenderFailed = false
            }
            // A first-load watchdog that deferred while backgrounded re-arms now, so a genuinely hung
            // compile is still surfaced (and one that finished in the background just fails the guard).
            if let w = pendingLoadWatchdog {
                pendingLoadWatchdog = nil
                if session == nil, loadingModel == w.active, modelSwapGeneration == w.gen {
                    armInitialLoadWatchdog(active: w.active, generation: w.gen)
                }
            }
            if backgroundPaused {
                backgroundPaused = false
                let resume = backgroundResumeSource
                backgroundResumeSource = nil
                if let resume { source = resume; start(resuming: true) }
            }
        case .background:
            guard scenePhaseActive else { return }
            scenePhaseActive = false
            flightRecorder.setForegrounded(false)   // flush the trail to disk before GPS pauses (below)
            syncRadar()                             // stop the weather-radar fetch in the background
            syncWind()                              // and the wind fetch
            clearTraffic()
            clearNRSTAssessment()                   // ranked from here; the return may be from anywhere
            // Stop capture so the feed isn't streamed/played in the background, and release the audio
            // session so the `audio` background mode can't keep the app awake (the battery drain + the
            // "I still hear ATC on the home screen" report).
            if isRunning { backgroundResumeSource = source; backgroundPaused = true; stop() }
            AudioSessionManager.deactivate()
            // Pause device GPS in the background so it doesn't drain the battery off-screen; resume on
            // foreground only if it was running (the map/Airports/plate viewer started it).
            // The last position stays, marked as old, so the map is not empty on the way back.
            gpsAwaySince = gpsClock()
            if deviceLocation.isRunning { deviceGPSPausedForBackground = true; deviceLocation.pause(now: gpsClock()) }
            refreshGPSStatus()
            syncTraffic()
            syncEONET()
            syncTFRs()
            syncConvective()
            syncRadarCells()
        case .inactive:
            break                       // transient — don't tear down the feed
        @unknown default:
            break
        }
    }

    /// Back on screen. How long away decides what is still the same flight.
    private func resumeGPSAlerts() {
        guard let since = gpsAwaySince else { return }
        gpsAwaySince = nil
        let away = gpsClock().timeIntervalSince(since)
        if away >= Self.gpsSilenceEndsAwayS {
            endGPSFlight()
        } else if away >= Self.gpsFlightEndsAwayS || away < 0 {
            gpsAlertPolicy.forgetFlight(keepsFalse: true)
        } else {
            gpsAlertPolicy.resume(now: gpsClock())
        }
        refreshGPSStatus()
    }

    /// Build the slow-tier LLM corrector, REUSING a cached llama.cpp engine for the `.local` backend
    /// so a whisper-model swap never reloads the ~400 MB GGUF. The engine loads at most once per app
    /// run; the cheap `LocalLLMCorrector` wrapper (knowledge/feedKey binding) is rebuilt each call.
    /// `makeLocalLLMEngine` returns nil until the GGUF is on disk, leaving the cache empty so the
    /// next build retries — so a fixer that finishes downloading later is picked up on the next swap.
    private func makeLLMCorrector(knowledge: ATCKnowledgeBase, feedKey: String?) async -> LLMCorrector? {
        guard correctionEnabled else { return nil }
        switch llmBackend {
        case .off:
            return nil
        case .foundation:
            return await Task.detached(priority: .utility) {
                makeFoundationModelsCorrector(knowledge: knowledge, feedKey: feedKey)
                    .map { wrapWithRemoteCascade($0, knowledge: knowledge, feedKey: feedKey) }
            }.value
        case .local:
            if cachedLLMEngine == nil || cachedLLMBackend != .local {
                // Serialize the ~400 MB GGUF load: reuse the in-flight build task so a concurrent caller
                // awaits it instead of starting a SECOND makeLocalLLMEngine (the deferred-LLM-on-Start path
                // can now overlap a settings-driven rebuildLLM). Created/read on the main actor before the
                // await, so a reentrant call finds the same task. Prevents an ~800 MB transient double-load.
                let task = llmBuildTask ?? {
                    let t = Task.detached(priority: .utility) { makeLocalLLMEngine() }
                    llmBuildTask = t
                    return t
                }()
                let engine = await task.value
                if llmBuildTask == task { llmBuildTask = nil }
                cachedLLMEngine = engine
                cachedLLMBackend = .local
            }
            guard let engine = cachedLLMEngine else { return nil }   // GGUF not present yet — retry next build
            return wrapWithRemoteCascade(
                LocalLLMCorrector(engine: engine, knowledge: knowledge, feedKey: feedKey),
                knowledge: knowledge, feedKey: feedKey)
        }
    }

    /// Rebuild and hot-swap the slow-tier LLM backend (off / local llama.cpp / Foundation Models) into
    /// the running session. Built off the main actor so a model load never janks the UI.
    private func rebuildLLM() {
        guard liveMode, let context = liveContext else { return }
        // Leaving the on-device backend frees the cached llama.cpp engine (and its ~400 MB).
        if !(correctionEnabled && llmBackend == .local) { cachedLLMEngine = nil; cachedLLMBackend = .off; llmBuildTask = nil }
        let feedKey = self.feedKey
        let knowledge = context.knowledge
        Task { session?.setLLM(await makeLLMCorrector(knowledge: knowledge, feedKey: feedKey)) }
    }

    /// The AI fixer GGUF finished downloading (it isn't bundled in the speech-only build). Drop any
    /// empty cached engine and rebuild the corrector so a running session starts using the fixer now,
    /// rather than only after the next model swap or relaunch.
    func refreshLLMAfterDownload() {
        cachedLLMEngine = nil; cachedLLMBackend = .off; llmBuildTask = nil   // force makeLocalLLMEngine to pick up the new GGUF
        rebuildLLM()
    }

    // MARK: controls

    /// Start (or resume) capture. `resuming: true` keeps the existing transcript/stats instead of
    /// clearing them (used by standby Resume and a model switch), so the console isn't wiped.
    func start(resuming: Bool = false) {
        guard liveMode else {           // no model → design/screenshot demo
            status = .live; detail = "Transcribing (demo)."; return
        }
        // First Start after a cool launch: the speech model was deliberately NOT loaded at launch (heat).
        // Kick the load off now with autostart, so capture begins the moment the model is ready. The
        // ModelLoadingView (records empty + loadingModel set) gives live progress meanwhile.
        if session == nil, let pending = pendingModelLoad {
            pendingModelLoad = nil
            beginModelLoad(models: pending.models, active: pending.active,
                           audioDir: pending.audioDir, autostart: true)
            return
        }
        // A model load is already in flight (the first Start already consumed the stash, or a Settings
        // model switch is compiling). A second Start tap must NOT fall through to the "unavailable"
        // error — the in-flight deferred load already carries the autostart intent and will begin
        // capture when it commits (L16/L18).
        if session == nil, loadingModel != nil {
            loadStartIntent = true
            detail = "Loading \(activeModelLabel)… capture starts when it’s ready."
            return
        }
        guard let session else {        // live build whose model failed to load
            status = .error
            detail = modelLoadError.map { "Speech model unavailable — \($0)" }
                ?? "Speech model isn't loaded yet. Re-download it in Settings › Models."
            return
        }
        // Build the LLM now (once) if it was deferred off the launch path — the pilot is about to
        // transcribe, so the correction tier should come online. Cached after the first build.
        if llmDeferred { llmDeferred = false; rebuildLLM() }
        // Microphone / USB capture needs an explicit permission grant first — without it
        // AVAudioEngine yields no input and the run just ends ("not activating").
        if source == .microphone || source == .usbAudio {
            // Mark the request in flight and snapshot what it is FOR (M4). The dialog is async: a
            // model swap (new session), a Stop, backgrounding, or a source re-pick can all happen
            // while it sits open. `.starting` is otherwise unused; it is the currency token the
            // completion re-checks so a stale grant can't start capture on changed state.
            status = .starting
            detail = "Waiting for microphone permission…"
            let requested = source
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    guard granted else {
                        self.status = .error
                        self.detail = "Microphone access denied. Enable it in Settings › Obelisk › Microphone."
                        return
                    }
                    // Abort SILENTLY if anything moved under the dialog — the user's later action
                    // (swap / Stop / background / re-pick) already put the app where it wants to be.
                    guard Self.captureRequestStillCurrent(sessionMatches: self.session === session,
                                                          status: self.status, sceneActive: self.scenePhaseActive,
                                                          source: self.source, requested: requested) else { return }
                    self.beginCapture(session: session, resuming: resuming)
                }
            }
            return
        }
        beginCapture(session: session, resuming: resuming)
    }

    /// Pure currency predicate for a returning mic-permission grant (M4). Capture may proceed only
    /// if the SAME session is still current, the request is still the in-flight `.starting` one, the
    /// scene is active, and the source hasn't been re-picked. Pure + nonisolated so it is unit-tested
    /// without the (untestable) system permission dialog.
    nonisolated static func captureRequestStillCurrent(sessionMatches: Bool, status: SessionStatus,
                                                       sceneActive: Bool, source: SourceKind,
                                                       requested: SourceKind) -> Bool {
        sessionMatches && status == .starting && sceneActive && source == requested
    }

    /// Apply a thermal-state change to `thermalSerious` with EXIT hysteresis (M7). Entering serious
    /// is immediate — protect transcription now. Leaving waits out `thermalExitDwell` of sustained
    /// cooling so a device oscillating at the threshold doesn't destroy + rebuild the map on every
    /// flip; a cancellable single-flight task (cancelled on any re-entry) guarantees exactly one
    /// pending clear, and it re-checks the LIVE thermal state at fire time.
    private func applyThermal(serious: Bool) {
        if serious {
            thermalClearTask?.cancel(); thermalClearTask = nil
            thermalSerious = true
        } else {
            guard thermalSerious, thermalClearTask == nil else { return }
            thermalClearTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.thermalExitDwell)
                guard !Task.isCancelled, let self else { return }
                // Re-check the live state — a re-entry during the dwell cancels this task, but guard
                // anyway against a spurious clear if the device is still hot.
                let stillHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                if !stillHot { self.thermalSerious = false }
                self.thermalClearTask = nil
            }
        }
    }

    /// Build the chosen source and start the session. mic/USB failures are surfaced to `detail`.
    private func beginCapture(session: TranscriptionSession, resuming: Bool) {
        let micFailure: @Sendable (String) -> Void = { [weak self] msg in
            Task { @MainActor in
                self?.status = .error
                self?.detail = msg
                // The session was activated before capture started; a mic failure flips status to
                // .error, which makes the session's own teardown guard (`== .live`) skip — so
                // release it here, otherwise the .playAndRecord session leaks (mic light stays on).
                AudioSessionManager.deactivate()
            }
        }
        // Transient capture notices (interruption paused / mic resumed) — detail line only, the
        // run stays live. Terminal problems keep going through `micFailure` above.
        let micNotice: @Sendable (String) -> Void = { [weak self] msg in
            Task { @MainActor in self?.detail = msg }
        }
        let src: AudioSource
        switch source {
        case .replay:
            guard !clips.isEmpty else { detail = "No demo clips available."; return }
            var feed: [Float] = []
            let silence = [Float](repeating: 0, count: 16_000)
            for c in clips { feed += c.audio; feed += silence }
            src = ArrayAudioSource(feed, chunkSamples: 8000, realtime: false)
        case .microphone:
            src = DeviceAudioSource(preferUSB: false, onFailure: micFailure, onNotice: micNotice)
        case .usbAudio:
            src = DeviceAudioSource(preferUSB: true, onFailure: micFailure, onNotice: micNotice)
        case .liveFeed:
            guard let resolved = try? StreamURLResolver.resolve(streamURL: streamURL.isEmpty ? nil : streamURL),
                  let url = URL(string: resolved) else {
                detail = "Enter a valid LiveATC link or stream URL."; return
            }
            // Wrap the feed so it also plays out the speakers (audible monitor); the speaker toggle
            // mutes via volume without disrupting the stream.
            audioMonitor.setMuted(!monitorEnabled)
            src = MonitoredSource(StreamAudioSource(url: url), monitor: audioMonitor)
        case .stratux:
            // Cockpit audio from the Stratux sidecar (raw 16 kHz PCM at <host>:<port>/audio.raw). On-
            // board ADS-B/GPS run over the always-on Stratux link (auto-enabled when this source is
            // picked), not through this capture path. Monitored like the feed so it can be heard/
            // verified on the ground (mute it in the cockpit via the speaker toggle).
            guard let stx = StratuxAudioSource(host: stratuxHost, audioPort: stratuxAudioPort,
                                               onTrouble: { [weak self] msg in Task { @MainActor in self?.detail = msg } }) else {
                detail = "Set a valid Stratux address in Settings › Stratux receiver."; return
            }
            audioMonitor.setMuted(!monitorEnabled)
            src = MonitoredSource(stx, monitor: audioMonitor)
        case .obelisk:
            // The Obelisk runs the SAME cockpit-audio sidecar as the Stratux — raw 16 kHz mono
            // S16LE at <host>:<port>/audio.raw — so `StratuxAudioSource` is reused verbatim rather
            // than duplicated. Only the address differs (the Obelisk's own AP is 192.168.4.1).
            //
            // Note this path does NOT touch `stratuxEnabled`: the Obelisk is audio-only, with no
            // ADS-B or GPS to link to. Whether it serves filtered or raw audio is the device's
            // decision, reported back in /health as `filter.commsight_source`.
            guard let obk = StratuxAudioSource(host: obeliskHost, audioPort: obeliskAudioPort,
                                               onTrouble: { [weak self] msg in Task { @MainActor in self?.detail = msg } }) else {
                detail = "Set a valid Obelisk address in Settings › Obelisk."; return
            }
            audioMonitor.setMuted(!monitorEnabled)
            src = MonitoredSource(obk, monitor: audioMonitor)
        }
        // Hold an active audio session for every source so transcription continues when the app is
        // backgrounded (the `audio` background mode is declared). mic/USB record; feed/replay/Stratux play.
        AudioSessionManager.activate(recording: source == .microphone || source == .usbAudio,
                                     preferUSB: source == .usbAudio)
        // Bind the source-appropriate preprocessor NOW: the session/pipeline was built at setupLive, but
        // the user can Stop → switch source → Start without rebuilding it, so re-pick the preset here so a
        // wideband source never keeps the internet feed's light preset (or vice-versa).
        session.setPreprocessor(livePreprocessor())
        session.start(source: src, label: source.rawValue, clearHistory: !resuming,
                      // Transient pipeline notices (failed decode, runaway noise) → the detail
                      // line, status stays .live (the Stratux onTrouble pattern).
                      onTrouble: { [weak self] msg in Task { @MainActor in self?.detail = msg } })
        if !resuming { callsignFilter = nil }   // a fresh transcript replaces history → drop a stale filter
        sourceLabel = source.rawValue
        detail = "Transcribing."
        syncTraffic()   // a live session started → the session-coupled ADS-B poller may begin (Stratux is independent)
        // Grounding follows the RUNNING source (settled here), not the picker. In-cockpit → resolve the
        // GPS vicinity now if a fix is ready (else it lands on the next GPS tick); LiveATC/replay → clear.
        groundingSource = source
        syncGrounding(force: true)
    }

    func stop() {
        loadStartIntent = false   // an explicit Stop cancels any pending "capture when the load lands" intent
        // Stop pressed WHILE the mic-permission dialog is open (status .starting, no run yet):
        // session.stop() would no-op on a never-started session, leaving isRunning stuck true. Move
        // to .stopped so the pending grant's currency check (status == .starting) aborts (M4).
        if status == .starting { status = .stopped }
        // The session releases the audio session itself (on Stop and on a natural end); the demo
        // path never activated one, so nothing to release here.
        if let session { session.stop() } else { status = .stopped }
        detail = "Stopped."
        syncTraffic()   // no live session → stop the session-coupled ADS-B poller (an enabled Stratux link keeps streaming)
        groundingSource = nil
        syncGrounding()   // no running in-cockpit source → drop any vicinity grounding
    }

    /// Enter standby: stop capture and release the audio session so a quiet, unattended feed
    /// stops draining the battery. Remembers whether a source was running so Resume can pick up
    /// where it left off.
    func enterStandby() {
        loadStartIntent = false   // parking in Standby cancels a pending first-Start-when-loaded intent
        if isRunning { resumeSource = source; stop() } else { resumeSource = nil }
        // Belt-and-suspenders: unconditionally release the audio session so the `audio` background mode
        // can't keep the app (and the audio hardware) awake in standby. stop() already does this on the
        // running path; this also covers the not-running path and any edge where the session lingered,
        // so once the screen locks the device can actually suspend instead of draining at full tilt.
        AudioSessionManager.deactivate()
        detail = "Standby — capture paused."
        standby = true
        // Standby exists to stop battery drain — the always-on Stratux link follows it down too
        // (`stratuxTrafficActive` gates on `!standby`; the stop() above only fired if capture ran).
        syncTraffic()
    }

    /// Leave standby. If a source was running when standby began, restart it; otherwise just
    /// return to the idle console.
    func exitStandby() {
        standby = false
        syncTraffic()   // re-open an enabled Stratux link on wake (the resume below only covers capture)
        if let s = resumeSource { source = s; start(resuming: true) }
        resumeSource = nil
    }

    // MARK: "What's new" popup

    /// Decide whether to show the "What's new" popup for this launch. Called once at the end of `init`,
    /// after the onboarding decision is final. Shows the catch-up of any builds the tester hasn't seen
    /// since `atc.lastSeenBuild`; records the running build silently when there's nothing to show.
    private func evaluateWhatsNew() {
        // Test/preview seam: force the full changelog regardless of the gate (dev builds report
        // CFBundleVersion "1", so the auto-path is otherwise dormant in the Simulator). It's a preview,
        // so it must NOT advance the persisted baseline (see `whatsNewDismissed`). Respect the onboarding
        // cover — a sheet can't present under a fullScreenCover — and defer to `finishOnboarding`.
        if CommandLine.arguments.contains("--whats-new") {
            whatsNewEntries = WhatsNew.visibleReleaseNotes
            whatsNewForcedPreview = true
            if !needsOnboarding { showWhatsNew = true }
            return
        }
        let current = WhatsNew.currentBuild()
        let lastSeen = UserDefaults.standard.integer(forKey: Self.lastSeenBuildKey)
        let entries = WhatsNew.autoShowEntries(lastSeen: lastSeen, current: current, onboarding: needsOnboarding)
        guard !entries.isEmpty else {
            // Nothing to show (already seen, a downgrade, or a relaunch): advance the baseline so the
            // next genuine update shows. While the onboarding gate is up, leave it to `finishOnboarding`
            // so a fresh install's baseline is set only once it's actually past onboarding. NOTE: an
            // absent key reads as 0 here, so an existing install updating from a pre-feature build (no
            // baseline yet) correctly gets the catch-up — that's the intended debut on the lean ship
            // path, where every truly-fresh install instead goes through onboarding first.
            if !needsOnboarding { markWhatsNewSeen() }
            return
        }
        whatsNewEntries = entries
        showWhatsNew = true
    }

    /// Record the running build as seen so the popup doesn't reappear until the next update. Never
    /// lowers the stored value (so a downgrade build can't replay an old changelog). Called after
    /// onboarding and (via `whatsNewDismissed`) when the sheet closes.
    func markWhatsNewSeen() {
        let stored = UserDefaults.standard.integer(forKey: Self.lastSeenBuildKey)
        UserDefaults.standard.set(WhatsNew.advancedBaseline(stored: stored, current: WhatsNew.currentBuild()),
                                  forKey: Self.lastSeenBuildKey)
    }

    /// The What's-new sheet was dismissed (button or swipe). Advance the baseline so it won't reappear
    /// until the next update — UNLESS it was a `--whats-new` preview, which must leave a genuine pending
    /// catch-up intact.
    func whatsNewDismissed() {
        if !whatsNewForcedPreview { markWhatsNewSeen() }
        whatsNewForcedPreview = false
    }

    func clear() {
        callsignFilter = nil   // a stale conversation filter over an empty transcript is confusing
        // In live mode `records`/`stats` are driven by `session.$records`/`$stats` via
        // `assign(to:)`, so clearing the local copies alone is reverted on the next
        // transmission. Clear the session's source-of-truth instead (the binding then
        // propagates the empty state); fall back to a local reset only in demo mode.
        if let session {
            session.clear()
        } else {
            records = []
            stats = LatencyStats()
        }
    }

    func runProofOfLife() {
        guard let engine, !clips.isEmpty else { return }
        polRunning = true
        Task {
            let result = await engine.proofOfLife(clips: clips, maxSnippets: clips.count)
            self.proofOfLife = result
            if let s = result.realtimeSpeed { self.measuredSpeed = s }
            self.polRunning = false
        }
    }

    // MARK: sidebar widget customization

    private static let widgetsKey = "atc.sidebarWidgets"

    /// Load the saved widget order, falling back to all widgets (declaration order) on first run
    /// or if the saved value is empty/corrupt.
    /// Default sidebar on a fresh install: the at-a-glance health (proof of life) + host info.
    /// The Latency widget (RTF/timing) is intentionally NOT shown by default — it's debug data the
    /// user can add from the "Add widget" menu (mirrors the `showDebug` default).
    static let defaultWidgets: [SidebarWidget] = [.proofOfLife, .host]

    static func loadWidgets() -> [SidebarWidget] {
        // UI-test determinism: ignore any persisted layout and start from defaults (the sidebar
        // layout otherwise carries across Simulator launches, polluting widget tests).
        if CommandLine.arguments.contains("--reset-widgets") { return defaultWidgets }
        guard let raw = UserDefaults.standard.array(forKey: widgetsKey) as? [String] else {
            return defaultWidgets
        }
        let parsed = raw.compactMap(SidebarWidget.init(rawValue:))
        // A deliberately-emptied sidebar (raw == []) is preserved; only fall back to defaults when
        // the key is absent (first run, handled above) or every saved id is unknown (raw non-empty).
        return parsed.isEmpty && !raw.isEmpty ? defaultWidgets : parsed
    }

    static func saveWidgets(_ w: [SidebarWidget]) {
        UserDefaults.standard.set(w.map(\.rawValue), forKey: widgetsKey)
    }

    /// Widgets not currently on the sidebar — the candidates the "Add widget" menu offers.
    var availableWidgets: [SidebarWidget] { SidebarWidget.allCases.filter { !widgets.contains($0) } }

    func addWidget(_ w: SidebarWidget) { guard !widgets.contains(w) else { return }; widgets.append(w) }
    func removeWidget(_ w: SidebarWidget) { widgets.removeAll { $0 == w } }

    /// Reorder during a drag: move `w` to sit immediately before `target`.
    func moveWidget(_ w: SidebarWidget, before target: SidebarWidget) {
        guard w != target, let from = widgets.firstIndex(of: w) else { return }
        widgets.remove(at: from)
        if let to = widgets.firstIndex(of: target) { widgets.insert(w, at: to) }
        else { widgets.append(w) }
    }

    // MARK: model selection + download gate

    /// All whisper variants present on disk: a downloaded folder per variant, with the bundled
    /// model filling the "small" slot when nothing was downloaded for it. Drives the engine's
    /// model map (so the Settings picker can switch between Small and Large).
    static func availableModelDirs() -> [String: String] {
        var m: [String: String] = [:]
        // Map key is the short `id` (what the picker + persisted `atc.activeModel` use); the value is
        // the on-disk folder, resolved via the entry's `variant` (≠ id for the stock "Large V2").
        for e in ModelCatalog.whisperEntries where ModelStore.isReady(e) {
            m[e.id] = ModelStore.localURL(for: e).path
        }
        // A BUNDLED required (Small) model is AUTHORITATIVE: it's baked into the app and verified at
        // build time, so prefer it over any downloaded copy — this sidesteps a failed/partial on-device
        // download of the same model leaving an unloadable folder. In a lean build bundledModelDir() is
        // nil, so a downloaded model still wins (unchanged behavior).
        if let bundled = bundledModelDir() { m["small"] = bundled }
        return m
    }

    /// Pick which model to activate from what's on disk: the user's saved choice when still present,
    /// else `small` (the only speech model), else any available variant (covers a device that still
    /// has a removed legacy variant on disk). Nil when nothing is available. Shared by first-launch
    /// (`init`) and post-download (`modelDidDownload`) so they never diverge.
    static func preferredActiveModel(from models: [String: String]) -> String? {
        if let saved = UserDefaults.standard.string(forKey: "atc.activeModel"), models[saved] != nil {
            return saved
        }
        if models["small"] != nil { return "small" }
        return models.keys.sorted().first
    }

    /// Accuracy-preference rank (lower = better). `small` is the only current model; legacy ids rank last.
    /// Used to decide which of two candidate models should win when several are resolving at once.
    static func preferredRank(_ id: String) -> Int { ["small"].firstIndex(of: id) ?? Int.max }

    /// Is a given whisper variant present on disk? Drives the Settings picker's enablement.
    func modelDownloaded(_ id: String) -> Bool { modelDirs[id] != nil }

    /// Load `active` as the live model from a no-working-model state (first launch / right after a
    /// download). Unlike `switchModel` there is nothing to fall back to, so a slow or failed load is
    /// SURFACED — and the download gate re-offered — instead of hanging on "Loading model…" forever.
    /// Shows the model actually being loaded (so the widgets don't keep showing the default "Small").
    /// Arm the 60 s first-load watchdog: a big model (Large V2 especially) can take a long time — or
    /// stall — to load the first time CoreML compiles it. If it's genuinely stuck, stop hanging on the
    /// spinner and surface a recovery. `Task.sleep` counts WALL time across suspension, so if the timer
    /// fires while BACKGROUNDED (a merely-suspended compile, not a stuck one) we don't wipe a fine model
    /// — we record a re-arm and `handleScenePhase(.active)` re-runs the check from the foreground, so a
    /// truly hung compile is still eventually surfaced instead of stranding the app on "Loading…".
    private func armInitialLoadWatchdog(active: String, generation gen: Int) {
        assert(!active.isEmpty, "armInitialLoadWatchdog: empty model id")
        assert(gen <= modelSwapGeneration, "armInitialLoadWatchdog: future generation")
        watchdogTask?.cancel()
        watchdogTask = Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)   // 60s — a first big-model compile can be slow
            guard !Task.isCancelled, modelSwapGeneration == gen, loadingModel == active, session == nil else { return }
            guard scenePhaseActive else { pendingLoadWatchdog = (active, gen); return }   // re-arm on foreground (L17)
            loadingModel = nil
            surfaceInitialLoadProblem(active: active,
                reason: "\(ModelCatalog.shortLabel(forID: active)) is taking too long to load — it may be too large for this device.")
        }
    }

    private func beginModelLoad(models: [String: String], active: String, audioDir: String?, autostart: Bool) {
        pendingModelLoad = nil          // an explicit load supersedes the deferred-launch stash
        loadStartIntent = autostart     // remember the Start intent so a fallback load can honor it (M13)
        self.modelDirs = models
        liveMode = true
        loadingModel = active            // `activeModelLabel` now reflects the model being loaded
        modelLoadStartedAt = Date()      // drives the on-screen elapsed timer
        modelLoadError = nil
        proofOfLife = nil                // drop the demo "performance check" so it doesn't show a stale model
        records = []; stats = LatencyStats()
        status = .idle                   // clear any demo `.live` state so loading isn't seen as "running"
        detail = "Loading \(ModelCatalog.shortLabel(forID: active))…"
        modelSwapGeneration += 1
        let gen = modelSwapGeneration
        watchdogTask?.cancel(); loadTask?.cancel()
        armInitialLoadWatchdog(active: active, generation: gen)
        let predecessor = loadTask   // chain anchor: a (possibly still-compiling) superseded load
        loadTask = Task {
            // Serialize CoreML compiles: cancellation cannot interrupt an in-flight WhisperKit
            // compile, so wait for the superseded load to actually RETURN before starting ours —
            // two multi-GB compiles resident at once can OOM-kill the app. The chain is strictly
            // linear (each task awaits only its immediate predecessor): no cycle, no deadlock; the
            // predecessor's own generation guard makes it bail promptly once its compile returns.
            if let predecessor { await predecessor.value }
            guard modelSwapGeneration == gen else { return }   // superseded while we queued
            let ok = await setupLive(models: models, active: active, audioDir: audioDir,
                                     cpuOnly: storedCPUOnly, autostart: autostart, generation: gen,
                                     deferLLM: !autostart)   // cold launch: don't load the LLM until Start
            guard modelSwapGeneration == gen else { return }
            if loadingModel == active { loadingModel = nil }
            if !ok, session == nil {
                surfaceInitialLoadProblem(active: active,
                    reason: modelLoadError.map { "Couldn’t load \(ModelCatalog.shortLabel(forID: active)): \($0)" }
                        ?? "Couldn’t load \(ModelCatalog.shortLabel(forID: active)).")
            }
        }
    }

    /// The user's chosen model wouldn't load and there is no usable model. Explain it, and if no
    /// reliable (fine-tuned) model is on disk, bring the download gate back so the Small model is one
    /// tap away — so a device that can't run the big model isn't left permanently stuck.
    private func surfaceInitialLoadProblem(active: String, reason: String) {
        modelLoadError = reason
        // Don't leave the app stranded with NO session — Start would silently fail and the widgets
        // would still read "Small" (the default `activeModel`) even though nothing is loaded. If the
        // Small model is downloaded, load it automatically so the app ends up usable; loading it also
        // commits it as the active model, so the next launch goes straight to Small instead of
        // retrying the model that won't load. Fall back FROM another model only (no Small→Small loop).
        if active != "small", modelDownloaded("small") {
            detail = "\(reason) Loading the Small model instead."
            // Carry the pilot's Start intent onto the fallback: if they pressed Start, capture should
            // begin once Small is up — not silently end at "Ready — press Start" (M13).
            beginModelLoad(models: modelDirs, active: "small", audioDir: audioDirPath, autostart: loadStartIntent)
        } else if !modelDownloaded("small") {
            loadStartIntent = false     // no model to carry Start onto — recovery needs a fresh user action (finding 1)
            detail = "\(reason) Download the Small model to continue."
            // Gated: this is a second route to the OnboardingDownloadView fullScreenCover, independent of
            // the init-time decision. Forcing needsOnboarding=false at init is NOT enough on its own —
            // a model-load failure here would slam the download wall over the EFB map.
            needsOnboarding = Features.transcription
        } else {
            // The Small (required) model failed to LOAD despite being on disk. This CAN be genuine corruption
            // — but it can also be a TRANSIENT failure (thermal/OOM/mmap race, or a false watchdog timeout),
            // and in the lean TestFlight build Small is the ONLY model, unrecoverable offline. So DON'T wipe
            // the sole model on the first failure (a red-hat finding): drop the resolution + offer a retry,
            // and only wipe for a clean re-download after it fails to load TWICE in a row (transient failures
            // clear the strike on the next good load; genuine corruption fails every time).
            loadStartIntent = false     // dead-end recovery — don't let a stale Start auto-capture a later load
            modelDirs["small"] = nil
            let strikeKey = "atc.modelCorruptCount.small"
            let strikes = UserDefaults.standard.integer(forKey: strikeKey) + 1
            UserDefaults.standard.set(strikes, forKey: strikeKey)
            if strikes >= 2 {
                UserDefaults.standard.set(0, forKey: strikeKey)
                try? FileManager.default.removeItem(at: ModelStore.whisperDir(ModelCatalog.small.variant ?? "small"))
                detail = "\(reason) The Small model looks corrupt — re-download it to continue."
            } else {
                detail = "\(reason) The Small model didn't load — reopen the app to retry, or re-download it."
            }
            needsOnboarding = Features.transcription   // see the note above — the other cover route
        }
    }

    /// Abandon an in-flight model swap and stay on the current (resident) model — used when the user
    /// re-selects the model that's still running while another is loading. The active model never left,
    /// so there's nothing to reload: supersede the load (bump the generation so its late result is
    /// discarded at the commit gate), cancel its tasks, and unlock the picker.
    private func cancelModelLoad(detail newDetail: String) {
        modelSwapGeneration += 1
        watchdogTask?.cancel(); watchdogTask = nil
        // Cancel but KEEP the reference: the next switch chains on `loadTask` to serialize CoreML
        // compiles — nil-ing it here would let that switch compile while the abandoned (cancelled
        // but non-interruptible) compile is still resident, re-opening the two-compiles OOM.
        loadTask?.cancel()
        loadingModel = nil
        detail = newDetail
    }

    /// Switch the active transcription model (Settings picker). Rebuilds the engine + live session
    /// against the chosen variant's folder. No-op if it isn't downloaded or is already active. A pick
    /// made while another model is loading supersedes that load; re-picking the running model cancels it.
    /// Preserves run state: if a source was live it restarts after the new model loads.
    func switchModel(_ id: String) {
        guard liveMode, modelDirs[id] != nil else { return }
        // An explicit Settings pick supersedes the deferred-launch stash: otherwise a later Start would
        // resurrect and load the OLD stashed model instead of the one just chosen (M12/M15). It is also
        // NOT a Start, so it must not inherit a stale Start intent (which would auto-capture a load the
        // user only meant to switch). A Start pressed WHILE this switch compiles re-sets the intent via
        // start()'s in-flight guard, so the intended mid-compile-Start (M13) still works (finding 1).
        pendingModelLoad = nil
        loadStartIntent = false
        // Let the user change their mind WHILE a model is compiling. The swap is non-destructive, so a
        // different pick just supersedes the in-flight load (the old model keeps running until whichever
        // load lands), and re-tapping the running model cancels the swap and stays put. Only re-tapping
        // the model already loading is a no-op. (This used to be a hard lock — EVERY tap was dropped for
        // the whole compile, trapping the user on "Loading…" with no escape.)
        if let loading = loadingModel {
            if id == loading { return }                              // already loading this one
            if id == activeModel, session != nil {                  // tap the still-running model → cancel
                cancelModelLoad(detail: "Staying on \(ModelCatalog.shortLabel(forID: id)).")
                return
            }
            // else: a different model → fall through and supersede the in-flight load.
        } else {
            // Nothing loading: skip a plain reselect of the active model — unless there's NO working
            // session (a prior load stranded us), in which case allow reselect to retry/recover.
            guard session == nil || id != activeModel else { return }
        }
        let wasRunning = isRunning
        // Do NOT stop() here. `setupLive` is non-destructive: the CURRENT model and its live run — a
        // feed, or the Stratux cockpit audio + ADS-B traffic + GPS — keep streaming until the new model
        // finishes compiling, then it swaps atomically and re-autostarts (`autostart: wasRunning`).
        // Tearing the run down up front would drop audio + traffic + GPS for the entire compile, and a
        // stalled first-compile would leave them dead behind the watchdog's "still using …" message.
        // Keeping the old run alive the whole time makes that message true and lets the traffic re-seed
        // in `setupLive` actually fire (it's gated on `trafficActive`, which needs the run still live).
        loadingModel = id                            // picker reflects the choice immediately
        detail = "Loading \(ModelCatalog.shortLabel(forID: id))…"   // friendly name, not the raw id
        modelSwapGeneration += 1
        let gen = modelSwapGeneration
        let models = modelDirs
        // Cancel the prior swap's tasks so a superseded (non-cancellable) compile stops doing work the
        // moment its in-flight CoreML step returns, instead of two heavy compiles contending at once.
        watchdogTask?.cancel()
        loadTask?.cancel()

        // Watchdog: a big model (e.g. Large V2) can take a long time — or stall — to load, especially
        // the first time CoreML compiles it for this device. The swap is non-destructive (the current
        // model stays loaded and usable the whole time), so if the new one hasn't landed after a grace
        // period, UNLOCK the picker rather than trapping the user on a spinner with no escape: they can
        // keep using the current model or pick another. The load keeps going; its result is applied
        // only if it's still the latest swap when it finishes (generation check in `setupLive`).
        watchdogTask = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)   // 30s grace
            guard !Task.isCancelled, modelSwapGeneration == gen, loadingModel == id else { return }
            loadingModel = nil
            detail = "\(ModelCatalog.shortLabel(forID: id)) is still loading — still using \(activeModelLabel). It’ll switch when ready, or pick another model."
        }

        let predecessor = loadTask   // chain anchor: the (possibly still-compiling) superseded load
        loadTask = Task {
            // Serialize CoreML compiles (see beginModelLoad): await the superseded load's actual
            // return before starting this one, so two heavy compiles never coexist in memory.
            if let predecessor { await predecessor.value }
            guard modelSwapGeneration == gen else { return }   // superseded while we queued
            let ok = await setupLive(models: models, active: id, audioDir: audioDirPath,
                                     cpuOnly: storedCPUOnly, autostart: wasRunning,
                                     preserveHistory: true, generation: gen)
            guard modelSwapGeneration == gen else { return }   // a newer switch owns the UI now
            if loadingModel == id { loadingModel = nil }
            if !ok {
                if session == nil {
                    // A reselect-to-recover attempt (no fallback model is resident) failed AGAIN — there
                    // is no previous model to "still use", so route to real recovery instead of a lie.
                    surfaceInitialLoadProblem(active: id,
                        reason: modelLoadError.map { "Couldn’t load \(ModelCatalog.shortLabel(forID: id)): \($0)" }
                            ?? "Couldn’t load \(ModelCatalog.shortLabel(forID: id)).")
                } else {
                    // The previous model is intact — tell the user and resume it if it had been running.
                    detail = "Couldn’t load \(ModelCatalog.shortLabel(forID: id)). Still using \(activeModelLabel)."
                    if wasRunning, !isRunning { start(resuming: true) }
                }
            }
        }
    }

    /// Where the live model comes from, preferring a user-downloaded model over a bundled one.
    /// Returns nil when neither exists (a lean TestFlight build before the first download).
    static func resolvedModelDir() -> String? {
        ModelStore.downloadedWhisperDir() ?? bundledModelDir()
    }

    /// Persisted "user skipped the download gate" flag (so we don't nag in demo mode each launch).
    private static let onboardingKey = "atc.onboardingDismissed"
    static var onboardingDismissed: Bool {
        get { UserDefaults.standard.bool(forKey: onboardingKey) }
        set { UserDefaults.standard.set(newValue, forKey: onboardingKey) }
    }

    /// Dismiss the first-launch gate. If the user skipped without downloading (still no model),
    /// remember it so the gate doesn't reappear; if a model is now present, no flag is needed.
    func finishOnboarding() {
        needsOnboarding = false
        if Self.resolvedModelDir() == nil { Self.onboardingDismissed = true }
        // The gate is gone, so a What's-new sheet can present now. A pending `--whats-new` preview that
        // was deferred under the cover shows here; otherwise this is a fresh install — start its "seen"
        // baseline at the current build so the catch-up popup debuts on the NEXT update, not on top of
        // first-run setup.
        if whatsNewForcedPreview { showWhatsNew = true }
        else { markWhatsNewSeen() }
    }

    /// A model finished downloading. If the app launched without one (demo mode), bring up the
    /// live session now so the gate's "Continue" lands in a working console. (GGUF downloads are
    /// picked up the next time the AI fixer backend is built.)
    func modelDidDownload(_ entry: ModelEntry) {
        guard entry.kind == .whisperKit else { return }
        modelSource = "downloaded"
        let models = Self.availableModelDirs()
        self.modelDirs = models
        // Already live WITH A WORKING session: don't disturb it. `small` is the only speech model now,
        // so there's nothing to auto-upgrade to. (A swap never tears down an active run.)
        if liveMode, session != nil {
            return
        }
        // No working model yet — first download, OR a prior load that never finished (e.g. a Large V2
        // that stalled). Load the model that JUST downloaded: it's the one the user asked for and the
        // one we can definitely use now, so the recovery "download a model that works" actually loads.
        guard models[entry.id] != nil else { return }
        // …but if a HIGHER-accuracy model is already loading, don't let this (smaller) one override it —
        // e.g. Small finishing after Large started loading. The better in-flight load wins; this model is
        // still recorded in modelDirs above, so it stays pickable in Settings.
        if let loading = loadingModel, Self.preferredRank(loading) <= Self.preferredRank(entry.id) { return }
        if value(forFlag: "--source") == nil, UserDefaults.standard.string(forKey: "atc.source") == nil,
           Self.bundledDemoClipsDir() != nil { source = .replay }
        beginModelLoad(models: models, active: entry.id, audioDir: Self.bundledDemoClipsDir(), autostart: false)
    }

    /// Read a `--flag value` pair from the launch arguments (used post-init by `modelDidDownload`).
    private func value(forFlag flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    // MARK: bundled resources

    /// Locate the CoreML model shipped inside the app bundle. The converter writes the
    /// `.mlmodelc` set into a sanitized-id subfolder, so we search for the
    /// `AudioEncoder.mlmodelc` marker (the same file `TranscriberEngine.modelAvailable`
    /// checks) and return its parent — no need to hardcode the model id. The model dir is
    /// added to the app target as a `type: folder` reference in project.yml, so it lands at
    /// `<bundle>/Models/…`. Returns nil for a model-less (demo-only) build.
    nonisolated static func bundledModelDir() -> String? {   // pure (Bundle+FileManager); callable off the main actor
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("Models") else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent == "AudioEncoder.mlmodelc" {
            return url.deletingLastPathComponent().path
        }
        return nil
    }

    /// The bundled diagnostic-clips folder (`manifest.json` + wavs) for the Replay demo,
    /// or nil if not shipped. Also a `type: folder` reference → `<bundle>/DemoClips/`.
    static func bundledDemoClipsDir() -> String? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("DemoClips") else { return nil }
        let manifest = dir.appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifest.path) ? dir.path : nil
    }

    private static func loadClips(_ audioDir: String) throws -> [DiagnosticClip] {
        struct Manifest: Decodable { struct Snip: Decodable { let file: String; let reference: String }; let snippets: [Snip] }
        let url = URL(fileURLWithPath: (audioDir as NSString).appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        return try manifest.snippets.map { s in
            DiagnosticClip(file: s.file, reference: s.reference,
                           audio: try AudioFile.load16kMono(path: (audioDir as NSString).appendingPathComponent(s.file)))
        }
    }

    // MARK: demo data

    private func seedSampleData() {
        let samples: [(String, String, Double, Double, Double, Double, [CorrectionEdit])] = [
            ("american twelve thirty four cleared to land runway one seven center", "14:32:04", 12.3, 16.0, 280, 0.08, []),
            ("delta eight ninety contact ground point niner", "14:32:19", 18.1, 21.2, 240, 0.09,
             [CorrectionEdit(from: "niner", to: "9", reason: "number", backend: "deterministic")]),
            ("skywest fifty six seventy turn left heading three four zero", "14:32:38", 24.0, 28.4, 360, 0.10, []),
            ("november three four five alpha bravo hold short runway one seven center", "14:33:01", 30.5, 35.1, 410, 0.11, []),
        ]
        records = samples.map { text, ts, s0, s1, trMs, rtf, edits in
            let display = edits.first.map { text.replacingOccurrences(of: $0.from, with: $0.to) } ?? ""
            var r = TranscriptRecord(
                text: text, streamStartS: s0, streamEndS: s1,
                audioDurationMs: (s1 - s0) * 1000, captureToTextMs: trMs + 140,
                transcribeMs: trMs, realTimeFactor: rtf,
                prompt: "Air traffic control radio transcript from KDFW Lone Star Approach. Runways: 17C, 35C.",
                corrected: edits.isEmpty ? "" : display, corrections: edits, timestamp: ts)
            r.callsign = CallsignExtractor.extract(r.display, knowledge: .shared)?.display   // demo: tag for the filter
            // Demo has no live acoustic clustering, so fuse content-only (affinity unknown) — the
            // same mapping the live path uses, so the sample renders real ATC/callsign chips.
            let lbl = TurnRoleTagger.classify(r.display, knowledge: .shared)
            r.role = lbl.role
            r.roleConfidence = lbl.confidence
            let fused = SpeakerFusion.fuse(ownRole: lbl.role, affinity: .unknown, callsign: r.callsign)
            r.roleFused = fused.roleFused
            r.speakerLabel = fused.label
            r.fusedFrom = fused.from
            return r
        }
        for r in records { stats.add(r) }
        status = .live
        detail = "Transcribing."
        proofOfLife = ProofOfLifeResult(passed: true, activeModel: "small", meanWER: 0.091,
                                        realtimeSpeed: 12.5, snippets: [], error: nil)
    }
}
