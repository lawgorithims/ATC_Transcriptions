import SwiftUI

/// App entry point. Owns the `AppModel` (appearance + session state) and hands it to
/// the console as an environment object.
@main
struct ATCTranscribeApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var downloads = ModelDownloadManager()
    @StateObject private var notes = NotesStore()
    @StateObject private var metars = MetarStore()
    @StateObject private var forecasts = ForecastStore()
    @StateObject private var tafs = TafStore()
    @StateObject private var battery = BatteryDiagnostics()   // opt-in on-device energy telemetry
    // What the pilot has paid for. A singleton (the non-view download singletons must read it too)
    // observed here so the view tree re-renders on a change — see EntitlementStore for why it is
    // deliberately NOT hung off AppModel.
    @StateObject private var entitlements = EntitlementStore.shared
    // The pilot's account on obeliskaerospace.com, required from this build: it also decides, once
    // and in its init, whether the sign-in screen is up at launch (see AccountGateLayer). Not a
    // singleton, unlike EntitlementStore: nothing outside the view tree reads it, and it
    // deliberately does NOT feed the entitlement gate yet — see the note in AccountStore for why
    // joining them now would be premature.
    @StateObject private var account = AccountStore()
    @StateObject private var cloudSync = CloudSyncHost()      // logbook + notes across the pilot's devices
    // Engine-sound listener (mag check + in-flight roughness advisory). Inert unless the
    // OBELISK_ENGINE_LISTENER gate is compiled in: every entry point checks Features.engineListener.
    @StateObject private var engineListener = EngineListener.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if canImport(MapLibre)
        // Before ANY map exists, and never anywhere later — see MapLibreAmbientCache.
        MapLibreAmbientCache.disable()
        #endif
        // Before any map exists: the only moment no reader can hold a superseded copy open, so it is
        // also when superseded copies are deleted (AvoidMapStore.reload).
        AvoidMapStore.shared.reload()
    }

    /// The MapLibre map is now the app's PRIMARY Map-tab engine (toggle: Settings → General → Map engine),
    /// so the old full-screen standalone globe screen is a debug-only harness reachable ONLY via the explicit
    /// `--maplibre` launch arg. The former `atc.experimentalMapLibreGlobe` UserDefault trigger is retired so a
    /// value left over from an earlier test can't hijack the whole app instead of showing the tab UI.
    ///
    /// ⚠️ `#if DEBUG` ONLY. The harness replaces `appRoot`, and `appRoot` is where the account screen
    /// lives (`AccountGateLayer`). In a release build a launch argument must not be a second way into
    /// the app that never meets it, so there this is always false.
    private var showMapLibrePrototype: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--maplibre")
        #else
        return false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if canImport(MapLibre)
            if showMapLibrePrototype {
                // Migration milestone 1: our real offline FAA tiles + filed route on the MapLibre globe.
                MapLibreChartScreen(model: model, onClose: {
                    UserDefaults.standard.set(false, forKey: "atc.experimentalMapLibreGlobe")
                })
            } else {
                appRoot
            }
            #else
            appRoot
            #endif
        }
    }

    private var appRoot: some View {
            RootTabView()                               // Transcript · Map · Plates · Airports · Notes · Logbook
                // The sign-in screen for a device that has not registered an account. An overlay
                // on this always-mounted root, never a cover and never a swap of the root: the
                // map, the stores and everything below in this chain keep running under it. Here,
                // before the environment objects, so that it reads them like any other view.
                .modifier(AccountGateLayer(whenItOpens: { sayStoreProblems() }))
                .environmentObject(model)
                .environmentObject(model.widgetStore)   // isolated widget-layout/probe store (see WidgetStore)
                .environmentObject(model.flightRecorder) // REC control + GPS bar + map breadcrumb observe this
                .environmentObject(model.logbook)       // saved flights (the Logbook tab)
                .environmentObject(downloads)
                .environmentObject(notes)               // hand-written notes library (PencilKit)
                .environmentObject(metars)              // live METAR + flight category for airport captions
                .environmentObject(forecasts)           // NWS 7-day outlook for the airport weather tab
                .environmentObject(tafs)                // TAF (Terminal Aerodrome Forecast) sub-tab
                .environmentObject(battery)             // battery/energy diagnostics
                .environmentObject(entitlements)        // tier/capability gate (see EntitlementStore)
                .environmentObject(account)             // the pilot's account (sign-in screen, Settings -> Account)
                .onAppear {
                    // Under the sign-in screen nobody would see these; the layer says them when it opens.
                    if account.gateIsOpen { sayStoreProblems() }
                    engineListener.context = model
                    engineListener.tick()
                    // Tag each battery sample with what the app is doing (transcription/map/GPS/Stratux).
                    battery.snapshotProvider = { [weak model] in model?.batterySnapshot ?? .placeholder }
                    // So an involuntary sign-out can wait for the wheels to stop — see
                    // AccountStore.discardCredentialWhenStopped() — and so the pilot's own Sign out and
                    // Delete account are refused until they do. A recording flight counts as moving,
                    // and so does one whose GPS has not answered yet since the app came back.
                    // The REAL aircraft: a flight the desk tools are simulating must not refuse a
                    // pilot, or an App Review tester, their own Delete account.
                    account.isMovingProvider = { [weak model] in model?.isRealAircraftMoving ?? false }
                }
                .onChange(of: scenePhase) { _, phase in
                    battery.setForegrounded(phase == .active)
                    engineListener.setForeground(phase == .active)
                    // An edit a full disk refused, or a file that would not open, is tried again.
                    model.logbook.retry()
                    notes.retry()
                    if phase == .active {
                        // Re-resolve on foreground: a subscription can lapse, renew or be refunded
                        // while the app is backgrounded, and from M3 StoreKit reports that here.
                        entitlements.refresh()
                        // Re-read the account too: a subscription can start, lapse or be cancelled
                        // on the website while the app sits in a flight bag. Silent and fail-open —
                        // only a definite 401 signs anyone out, and a sign-out never brings the
                        // sign-in screen back over a running app.
                        Task { await account.refresh() }
                        // And a sync pass, because the other device's edits land while this one was
                        // in the bag. A no-op unless Features.cloudSync is on.
                        Task { await cloudSync.syncNow() }
                    }
                }
                .task {
                    // Built here rather than as a @StateObject because it needs the two stores — see
                    // CloudSyncHost. Does nothing at all in a build without the cloud-sync gate.
                    await cloudSync.start(logbook: model.logbook, notes: notes)
                }
                .task {
                    // One refresh at launch for a pilot who is already signed in. No-ops with no
                    // credential. (A device that has not registered does make a call of its own: the
                    // sign-in screen asks the account host whether it is there. See AccountGateView.)
                    await account.refresh()
                }
                // "Open in Obelisk" from ForeFlight's share sheet (a Garmin .fpl) imports the route.
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    Self.openPlan(url, in: model)
                }
                // REC still shows recording while a full disk keeps the trail from being saved.
                .onReceive(model.flightRecorder.$persistFailed.removeDuplicates()) { failed in
                    guard failed else { return }
                    model.say("The recording is not being saved to this device. Storage may be full. "
                              + "Keep the app open.", icon: "exclamationmark.triangle", tone: .warn)
                }
    }

    /// Records that could not be read at launch. The Logbook and Notes tabs keep their own notices up;
    /// this is for a pilot who opens neither.
    private func sayStoreProblems() {
        let problems = [model.logbook.loadProblem, notes.loadProblem, model.flightRecorder.recoveryProblem]
        guard let first = problems.compactMap({ $0 }).first else { return }
        model.say(first, icon: "exclamationmark.triangle", tone: .warn)
    }

    /// Open a shared .fpl and say how it went where the pilot is looking. `importFPL` answers in the map's
    /// status strip, which other tabs do not show and nothing clears, so its words are moved to a message.
    @MainActor static func openPlan(_ url: URL, in model: AppModel) {
        let before = model.detail
        let lastSaid = model.transientMessage?.id
        let ok = model.importFPL(url)
        let outcome = model.detail
        model.selectedTab = .map
        guard outcome != before else { return }
        model.detail = before
        // The import may just have warned that it removed an approach. There is one message slot, so that
        // warning goes first in the same message instead of being replaced by the good news.
        let warning = model.transientMessage.flatMap { $0.id != lastSaid && $0.tone == .warn ? $0.text + " " : nil }
        let good = ok && warning == nil
        model.say((warning ?? "") + outcome, icon: good ? "checkmark.circle" : "exclamationmark.triangle",
                  tone: good ? .good : .warn)
    }
}
