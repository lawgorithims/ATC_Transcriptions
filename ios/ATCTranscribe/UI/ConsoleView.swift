import SwiftUI

/// Height of the console's opaque top chrome, reported up from the chrome itself so the full-bleed map
/// underneath can keep its own controls clear of the bars. `max` because only one chrome view reports,
/// and the tallest reading is the one that actually occludes.
struct TopChromeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The live console — a SwiftUI port of the browser UI (`server/static/*`): brand +
/// status pills, a source/controls bar, the live transcript, and a latency/host
/// sidebar. Adapts to a 2-column layout on iPad (regular width) and a stacked scroll
/// on iPhone (compact).
struct ConsoleView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: ModelDownloadManager
    @EnvironmentObject var widgets: WidgetStore
    @EnvironmentObject var metars: MetarStore     // re-passed into sheets (they don't inherit reliably)
    @EnvironmentObject var account: AccountStore   // ditto — SettingsSheet's Account page needs it
    /// ⚠️ OBSERVED DIRECTLY, NOT THROUGH `model`. `FlightRecorder` is a NESTED ObservableObject, so it
    /// does not republish `AppModel` (the Flight Bag C2 rule) — reading `model.flightRecorder.recovered`
    /// would compile, render once, and never update, which is how the recovery banner would have
    /// failed to appear in exactly the situation it exists for. It is injected at the app root.
    @EnvironmentObject var recorder: FlightRecorder
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.scenePhase) private var scenePhase

    /// Strips slide in from under the heading bar and fade — a "drop-down" reveal that pushes the
    /// transcript down (it's maxHeight:.infinity below) rather than covering it. The toggles are
    /// wrapped in `withAnimation` at the tap site, which is what drives these transitions.
    static let barTransition: AnyTransition = .move(edge: .top).combined(with: .opacity)

    /// MEASURED height of the opaque top chrome, handed to the full-bleed map so its own controls stay
    /// out from under the bars. Starts at 0 and is corrected on the first layout pass; `MapHostView`
    /// floors it, so the pre-measurement frame is safe rather than pinned to the screen top.
    @State private var topChromeHeight: CGFloat = 0

    var body: some View {
        let p = model.palette
        ZStack {
            // The map is the home screen — always behind everything, with the widgets floating over it.
            // It is FULL-BLEED: the chrome below is painted OVER it, so the map must be told how tall that
            // chrome is or its own controls end up behind the bars (see topChromeHeight).
            MapHostView(widgets: widgets, topChrome: topChromeHeight).environmentObject(model)
            VStack(spacing: 0) {
                topChrome
                    // MEASURE the opaque chrome and hand its height to the map. The map can't derive this:
                    // the band is TopBar plus up to five conditional strips, each of which re-wraps with
                    // Dynamic Type and content, so every constant guess is wrong in some state — which is
                    // precisely how the plate gear ended up unreachable behind the InputBar.
                    .background(GeometryReader { g in
                        Color.clear.preference(key: TopChromeHeightKey.self, value: g.size.height)
                    })
                    .onPreferenceChange(TopChromeHeightKey.self) { h in
                        // Hop off the layout pass before touching @State, and ignore sub-point jitter so a
                        // re-wrapping caption can't drive a render loop.
                        Task { @MainActor in
                            if abs(topChromeHeight - h) > 0.5 { topChromeHeight = h }
                        }
                    }
                homeArea
            }
            // Bars taller than the window (a phone on its side with several banners up) run off the BOTTOM.
            // Without the zero minimum they grew this view, which was then centered: the top bar, with
            // NRST on it, went off the top.
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            // Map chrome that must out-rank the pilot's floating cards — the NRST button and the
            // winds-aloft altitude slider. It lives HERE, above `homeArea`, because a control with no
            // second route in must not be coverable by a card (see `MapChrome`). Suppressed in standby,
            // where `homeArea`'s Resume banner owns the screen and nothing is meant to be live.
            if !model.standby {
                MapChrome(widgets: widgets, topInset: max(topChromeHeight, 96),
                          live: scenePhase != .background && !model.showRouteMap && model.selectedTab == .map)
                    .environmentObject(model)
            }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        // What the app says once — see `TransientMessage`. An OVERLAY, not a row in the banner
        // stack: a message that appears and leaves must not reflow the map, the advisories and the
        // bottom bar on its way in and out. Above the tab bar and the GPS strip so it covers no
        // readout, and ignoring the keyboard so it does not ride up over a route being typed.
        .overlay(alignment: .bottom) {
            if let m = model.transientMessage {
                TransientMessageView(message: m, palette: p) { model.dismissTransientMessage() }
                    .padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .ignoresSafeArea(.keyboard)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: model.transientMessage)
        .sheet(isPresented: $model.showSettings) {
            SettingsSheet().environmentObject(model).environmentObject(downloads)
                .environmentObject(account)
        }
        .sheet(isPresented: whatsNewPresented) {
            WhatsNewSheet().environmentObject(model)
        }
        .sheet(isPresented: $model.showMicCalibration) {
            MicCalibrationSheet().environmentObject(model)
        }
        .sheet(isPresented: $model.showDemoClimate) {          // --demo-climate: synthetic Airport Climate card
            AirportClimateView(palette: model.palette, theme: model.theme, ident: "KDEN",
                               coord: Coord(lat: 39.8617, lon: -104.6731))
        }
        // ⚠️ GATE THE PRESENTER, NEVER THE BODY. A fullScreenCover has no interactive dismiss on iOS,
        // and the only code that clears `needsOnboarding` is finishOnboarding(), reachable only from
        // buttons INSIDE OnboardingDownloadView. Gate the body and a build that still sets the flag
        // presents an empty, undismissable cover over the whole app — bricked, with no way out but a
        // reinstall. Belt-and-braces with the AppModel gating: this modifier cannot present even if some
        // future path sets the flag again.
        .fullScreenCover(isPresented: Binding(
            get: { Features.transcription && model.needsOnboarding },
            set: { model.needsOnboarding = $0 })) {
            OnboardingDownloadView().environmentObject(model).environmentObject(downloads)
        }
        .fullScreenCover(isPresented: $model.showRouteMap) {
            RouteMapSheet().environmentObject(model)
        }
        .sheet(isPresented: $model.showDownloads) {
            NavigationStack { DownloadsView(bag: model.plateBag).environmentObject(model) }
        }
        .sheet(isPresented: $model.showMapSearch) {
            MapSearchSheet(onPick: {
                // Switch to the Map tab so the centred result + its object card are actually visible —
                // from the Transcript/Notes tab a pick otherwise only moved the hidden map (M9).
                model.selectMapObject($0); model.showMapSearch = false; model.selectedTab = .map
            }, initialQuery: "")
                .environmentObject(model)
        }
        // On compact width the tapped-object info is a bottom sheet; on regular it's a floating side panel.
        .sheet(item: compactProbe) { result in
            MapObjectSheet(result: result).environmentObject(model)
        }
        // Compact-width NRST: the ranked glide list rides a sheet (no floating canvas on iPhone).
        .sheet(isPresented: $model.showNRSTSheet) {
            NRSTSheet().environmentObject(model).environmentObject(metars)
        }
        // A rotation or Split View change to REGULAR width brings up the floating canvas, which mounts
        // the panel again behind the still-presented sheet — two live copies, two refresh loops. Drop
        // the sheet; the panel the pilot came for is now on the canvas.
        .onChange(of: hSize) { _, new in
            if new == .regular { model.showNRSTSheet = false }
            model.isCompactWindow = (new == .compact)
        }
        // ⚠️ THE WINDOW'S SIZE CLASS, RECORDED WHERE IT IS TRUE. A view inside a presented SHEET
        // reads its own compact environment, not the app window's — so a sheet-hosted caller of
        // `armEmergency(compact:)` on an iPad armed the compact path and raised the NRST sheet
        // instead of the docked panel. This is the only place the real answer is in scope.
        .onAppear { model.isCompactWindow = (hSize == .compact) }
        // ⚠️ NOT SWIPE-DISMISSIBLE. A swipe clears `pendingLoggedFlight` without calling either
        // `save()` or `discard()`, so the flight stays in the pending slot on disk and silently
        // reappears at the NEXT launch — which reads, to the pilot who just flew it, exactly like the
        // logbook having dropped their flight. Save and Discard are one tap away — plus a way back to
        // the map: over a LIVE recording the X keeps recording (nothing pending is left behind then),
        // and over a stopped one "Close and keep for later" holds the flight and says REC opens it again.
        .sheet(item: $model.pendingLoggedFlight) { flight in   // recording stopped → save-to-logbook prompt
            SaveFlightSheet(flight: flight, live: model.flightRecorder.isRecording).environmentObject(model)
                .interactiveDismissDisabled()
        }
        // The pulsing search highlight lives only while ITS object card is the active probe. When that card
        // is closed (probe → nil) or a different object is selected (probe id changes), drop the highlight —
        // a result the pilot filed into the route keeps showing on its own as a route waypoint pin.
        .onChange(of: widgets.mapProbe?.id) { _, id in
            if id != model.searchHighlight.map({ "sel-\($0.id)" }) { model.clearSearchHighlight() }
        }
        .animation(.easeInOut(duration: 0.25), value: model.theme)
        .onAppear {
            Haptics.prepare()   // warm the Taptic engine so the first button tap is felt (iPhone only)
            // ⚠️ EVERYTHING IN THIS `if` IS A TRANSCRIPTION DOWNLOAD, AND IT USED TO BE UNCONDITIONAL.
            // Between them the two calls below pull ~865 MB from HuggingFace — the 465 MB speech model
            // and the 400 MB AI-fixer GGUF — on EVERY launch until they land, with no user action, no
            // progress UI outside the (now hidden) transcription surfaces, and no Wi-Fi check. In an
            // EFB-only build that is a multi-hundred-megabyte background transfer, possibly on cellular,
            // for a feature the app does not expose. `prefetchChartsOnLaunch()` stays OUTSIDE the gate —
            // that one is the EFB chart warm-up and must keep running.
            if Features.transcription {
            // Bridge a finished download back to the model so it can load a model that wasn't
            // present at launch (lean TestFlight build → first-run download → live console).
            downloads.onReady = { entry in
                model.modelDidDownload(entry)
                // The AI context fixer rides along with whichever speech model the user downloads, so
                // correction works regardless of which model they picked. Idempotent, and skipped when
                // the fixer is bundled into the app.
                if entry.kind == .whisperKit, !ModelStore.isReady(ModelCatalog.llm), bundledLLMModelPath() == nil {
                    downloads.download(ModelCatalog.llm)
                }
                // The fixer just landed → rebuild the corrector so a running session starts using it
                // (otherwise it's only picked up on the next model swap / relaunch).
                if entry.id == ModelCatalog.llm.id { model.refreshLLMAfterDownload() }
            }
            // Build 21+: pull the required Small model in the background when a downloaded install lacks
            // it (variant bump left the old Small stale). No-op when Small is bundled (modelSource then
            // reads "bundled") or already present.
            if model.modelSource == "downloaded", !ModelStore.isReady(ModelCatalog.required) {
                downloads.download(ModelCatalog.required)
            }
            // The AI fixer isn't bundled in the speech-model-only build — fetch it on first launch if it
            // isn't present yet, so correction works. The app transcribes without it (vocabulary-only)
            // until it lands, then `refreshLLMAfterDownload` switches it on.
            if !ModelStore.isReady(ModelCatalog.llm), bundledLLMModelPath() == nil {
                downloads.download(ModelCatalog.llm)
            }
            }   // end Features.transcription
            // Warm the FAA chart catalog + prefetch the packs around the device and the filed route in the
            // background, so opening the route map is instant instead of a cold catalog fetch + download.
            model.prefetchChartsOnLaunch()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Backgrounding stops capture + releases audio (no background streaming/drain); ADS-B is
            // paused/cleared; foregrounding resumes what was running.
            model.handleScenePhase(newPhase)
        }
    }

    private var hairline: some View { Rectangle().fill(model.palette.border).frame(height: 1) }

    /// What's New waits for the sign-in screen to go.
    ///
    /// That screen (`AccountGateView`) is an overlay in the view tree, and a sheet presents above
    /// the whole tree, so without this an update's first launch on a device with no account would
    /// put the release notes over the sign-in form. Same rule as the onboarding cover in `body`:
    /// the condition goes in the presenter's getter, and `showWhatsNew` itself is left alone, so the
    /// notes are still owed and come up once the gate has opened (and, in a launch that began
    /// behind it, once the aircraft is not moving; see below). Only ever a delay: the gate cannot
    /// close again once it is open.
    ///
    /// A computed property, not an inline `Binding(...)`, so `body`'s modifier chain is no longer
    /// than it was. See `NextCycleDialogs` in `DownloadsView.swift` for what one more link can cost.
    private var whatsNewPresented: Binding<Bool> {
        // The sign-in screen can take itself away at thirty knots, and can be continued past as soon
        // as the aircraft moves. In a launch that began behind it, the notes must not land on the map
        // at that moment, so they also wait for a stop. A launch that never showed the sign-in screen
        // is untouched: the notes come up when they always did.
        Binding(get: {
                    model.showWhatsNew && account.gateIsOpen
                        && !(account.askedAtLaunch && model.isRealAircraftMoving)
                },
                set: { model.showWhatsNew = $0 })
    }

    /// Stands in for `InputBar` as the render site of `model.detail` in the EFB-only build.
    ///
    /// In a gated build every remaining writer of `detail` is an EFB one — flight-plan import
    /// (AppModel importFPL) and "…isn't published at this airport" when a procedure fails to load — so
    /// this surfaces exactly the messages a beta tester needs and nothing about transcription. Collapses
    /// to zero height when there is nothing to say, so the map keeps the space.
    @ViewBuilder private var efbStatusStrip: some View {
        if !model.detail.isEmpty {
            let p = model.palette
            HStack(spacing: 8) {
                Image(systemName: "info.circle").font(.system(size: 12, weight: .semibold))
                Text(model.detail).font(.dsLabelS).lineLimit(2)
                Spacer(minLength: 0)
            }
            .foregroundStyle(p.textDim)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(p.surfaceAlt)
            .overlay(alignment: .bottom) { Rectangle().fill(p.border).frame(height: 1) }
            .accessibilityIdentifier("efb-status-strip")
            .transition(Self.barTransition)
        }
    }

    /// Below the top bar: floating widgets over the map (regular width), or a bottom transcript card with
    /// the map showing above it (compact). The area is transparent, so taps on the open map reach it.
    ///
    /// The console's OPAQUE top chrome — everything painted over the full-bleed map. Lifted into one
    /// view so a single `.background(GeometryReader)` measures BOTH branches (the plate menu and the
    /// TopBar+strips stack) and the map gets one honest number instead of a constant that is only right
    /// in the strips-collapsed state.
    @ViewBuilder private var topChrome: some View {
        // The plate menu (dropped from the top) OVERRIDES the console top bar while it's open — the bars,
        // not the warnings. It can stay open for the whole approach, so MISSED and every safety banner sit
        // above it, where a short window cuts the menu before it cuts them.
        if let plate = model.plateOverlay, model.showPlateMenu {
            VStack(spacing: 0) {
                if let appr = model.activeApproach { activeApproachStrip(appr) }
                if let eng = model.nrstEngagement { nrstEngagedStrip(eng) }
                stormBanner
                if let sug = model.efbSuggestion { efbSuggestionBanner(sug) }   // MISSED asks its question here
                positionBanners
                PlateMenuBar(state: plate).environmentObject(model)
                    .transition(Self.barTransition)
                    .twoFingerSwipeDown {           // two-finger drag-down also closes the menu
                        withAnimation(.easeInOut(duration: 0.2)) { model.showPlateMenu = false }
                    }
                awarenessBanners
            }
        } else {
            VStack(spacing: 0) {
                TopBar()
                if warningsFirst {
                    stormBanner
                    positionBanners
                    // MISSED and the question it asks come before anything that can be tall. The question is
                    // under the strip, so that it does not push MISSED out from under the finger.
                    if let appr = model.activeApproach { activeApproachStrip(appr) }
                    if let sug = model.efbSuggestion { efbSuggestionBanner(sug) }
                }
                // The Input strip (source picker + setup) is the one genuinely bar-shaped control; it stays
                // as a toggleable strip under the top bar. Everything else is now a floating widget.
                //
                // ⚠️ InputBar is an INDEPENDENT render site from the heading-bar input-toggle, and
                // `showInputBar` defaults to TRUE (AppModel "atc.bar.input"), so gating only the toggle
                // button would leave the whole transcription source strip on screen.
                //
                // ⚠️ It also holds the ONLY render site of `model.detail` in the app (see :1872 region).
                // Flight-plan import — an EFB feature that must keep working — writes all three of its
                // outcomes there (AppModel importFPL: too large / unreadable / imported), reached from
                // the "Open in Obelisk" .fpl share-sheet hand-off. Gating InputBar without replacing
                // that surface makes FPL import succeed or fail in total silence. So the gated build
                // renders `detail` on its own thin strip in the same slot.
                if Features.transcription {
                    if model.showInputBar { InputBar().transition(Self.barTransition) }
                } else {
                    efbStatusStrip
                }
                if model.showFlightPlanBar { FlightPlanBar().transition(Self.barTransition) }
                if let appr = model.activeApproach {
                    // The strip itself is at the top (see `warningsFirst`).
                    // The re-join chooser sits on its OWN row, below the strip and deliberately not
                    // beside MISSED: changing the entry rewrites the route, and a control that does
                    // that has no business one thumb-width from the go-around button.
                    if model.approachEntryOptions.count > 1 { entryChooserRow(appr) }
                    if let brief = model.approachBrief, brief.hasContent { briefRow(brief) }
                    if !model.approachComs.isEmpty { comsRow() }
                    if appr.hasCodedMissed { missedSequenceRow(appr) }
                    // Published holds ride directly under the approach strip, in flight order.
                    ForEach(appr.holds) { holdRow($0, appr: appr) }
                }
                if let plate = model.plateOverlay { plateStrip(plate) }
                if let proc = model.previewedProcedure { procedureStrip(proc) }
                // The engine-out engagement strip outranks every advisory below it — it is the one
                // "you are currently doing this" mode banner that must never be scrolled behind chatter.
                if let profile = model.approachProfile { approachProfileStrip(profile) }
                if let eng = model.nrstEngagement { nrstEngagedStrip(eng) }
                // A recording the app died in the middle of outranks every advisory below it. Those
                // describe the world, which will still be there in a minute; this one is unsaved data
                // with a pilot about to press REC on top of it (see RecoveredRecordingBanner).
                if let rec = recorder.recovered {
                    RecoveredRecordingBanner(recovered: rec, palette: model.palette,
                                             onResume: { model.resumeRecoveredRecording() },
                                             onSave: { model.saveRecoveredRecording() })
                        .transition(Self.barTransition)
                }
                // The storm-penetration warning sits ABOVE the satellite-hazard banner and the EFB
                // suggestion, and that ordering is deliberate: a wildfire 40 NM off the route is
                // awareness, while a thunderstorm the projected track enters in eight minutes is the
                // one advisory in this stack with a deadline on it.
                if !warningsFirst { stormBanner }
                rainBanner
                if !warningsFirst, let sug = model.efbSuggestion { efbSuggestionBanner(sug) }
                fireBanner
                if !warningsFirst { positionBanners }
            }
            // Two-finger drag UP over the top bars collapses the expandable strips (TopBar's toggles
            // reopen them). Single-finger interaction with the strips is unaffected.
            .twoFingerSwipeUp {
                guard model.showInputBar || model.showFlightPlanBar else { return }
                Haptics.impact(.light)
                withAnimation(.easeInOut(duration: 0.2)) {
                    model.showInputBar = false
                    model.showFlightPlanBar = false
                }
            }
        }
    }

    /// An active approach alone can fill the screen: its brief, radio list, missed sequence and profile. On a phone,
    /// either way up, and on an iPad held sideways at a large airport. The warnings, MISSED and any question
    /// waiting for an answer go above all that, or they are off the screen.
    private var warningsFirst: Bool { hSize != .regular || vSize == .compact || model.activeApproach != nil }

    @ViewBuilder private var stormBanner: some View {
        if !model.convectiveThreats.isEmpty {
            ConvectiveAlertStrip().transition(Self.barTransition)
        }
    }

    /// Rain about to start over the aircraft. Below the storm warning (the model already hides it while one
    /// is up) and above the awareness banners: it has a time on it.
    @ViewBuilder private var rainBanner: some View {
        if let rain = model.rainNowcastBanner {
            RainNowcastBanner(result: rain, palette: model.palette, positionNote: model.lastPositionNote(),
                              onOpen: { model.openOwnshipRainCard() },
                              onDismiss: { model.dismissRainBanner() })
                .transition(Self.barTransition)
        }
    }

    @ViewBuilder private var fireBanner: some View {
        if let hz = model.hazardAlert, !hz.isEmpty { hazardBanner(hz) }
    }

    @ViewBuilder private var awarenessBanners: some View { rainBanner; fireBanner }

    /// Whether the position itself can be believed.
    @ViewBuilder private var positionBanners: some View {
        // A SIMULATED position outranks every other advisory in this stack: any of them may be
        // read as describing the airplane, and while this is armed none of them do.
        SimulatedGPSBanner(deviceLocation: model.deviceLocation, palette: model.palette) {
            model.disarmSimulator()
        }
        // GPS integrity / interference advisory. It belongs HERE in the bar stack, not as an
        // overlay on the map: the map is full-bleed UNDER this chrome, so a top-aligned overlay
        // on it renders beneath the top bar and is never seen.
        if let content = model.gpsBanner {
            GPSIntegrityBanner(content: content, displacedM: model.gpsIntegrity.displacedM,
                               roughM: model.gpsRoughM, palette: model.palette,
                               onDismiss: { model.dismissGPSIntegrityBanner() },
                               onSilence: {
                                   model.silenceGPSAlerts()
                                   model.say("GPS alerts are silenced for this flight. Turn them on in Settings \u{203A} General.",
                                             icon: "bell.slash")
                               })
        }
    }

    /// Shown whenever a plate is superimposed on the map. Two jobs, both of which were missing:
    ///
    /// 1. It is the persistent "a plate is on the map" indicator — until now NOTHING in the chrome said
    ///    so; the words "Plate on map" lived only inside the menu you had to already have open.
    /// 2. It is an entry point to the plate menu that CANNOT be occluded, because it lives inside the
    ///    same opaque chrome that swallowed the corner gear. The gear rides map geometry, so it depends
    ///    on a measurement, a coordinate space and two engines' anchor streams; this depends on nothing.
    ///    Opacity / invert / hide must never be reachable only through geometry that can go wrong.
    ///
    /// Deliberately NOT gated on size class, `showInputBar`, or any pilot-toggleable flag — the moment it
    /// can be switched off it stops being a guarantee.
    private func plateStrip(_ plate: PlateOverlayState) -> some View {
        let p = model.palette
        return HStack(spacing: 8) {
            Image(systemName: "doc.richtext").foregroundStyle(p.accent)
            Button {
                Haptics.impact(.light)
                withAnimation(.easeInOut(duration: 0.2)) { model.showPlateMenu = true }
            } label: {
                HStack(spacing: 6) {
                    Text("Plate on map · \(plate.airport) · \(plate.name)")
                        .font(.dsLabelBold).foregroundStyle(p.text).lineLimit(1)
                    Image(systemName: "slider.horizontal.3").font(.dsLabelS).foregroundStyle(p.textDim)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("plate-strip")
            Button { Haptics.impact(.light); model.clearPlateOverlay() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(p.textDim)
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("clear-plate")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(p.surface)
        .transition(Self.barTransition)
    }

    /// Shown while an approach is ACTIVE: which approach is being flown, and the MISSED APPROACH
    /// control. Lives in the opaque top chrome (like the plate strip) so it can never be occluded by
    /// map geometry — a go-around is the last moment to be hunting for a button.
    ///
    /// "Missed" does NOT mutate the plan directly: it raises the same one-tap confirmation an ATC
    /// instruction does, so the go-around is reviewed and accepted through wiring the pilot already
    /// knows, and lands in the same reversible audit trail.
    /// One published hold on the active approach: which entry to fly for the direction the aircraft is
    /// arriving from, and — for a course reversal — a switch to skip it.
    ///
    /// The entry is stated in full ("Teardrop entry — cross the fix, turn to about 240°…") rather than
    /// just named, because the sector name alone is the part a pilot can most easily invert under load.
    /// The skip is offered ONLY for the course reversal: a NoPT arrival, a straight-in clearance or
    /// radar vectors all omit it legally, whereas the missed-approach hold is the published end of the
    /// go-around and is shown read-only.
    @ViewBuilder private func holdRow(_ hold: ApproachHold, appr: ActiveApproach) -> some View {
        let p = model.palette
        let skipped = appr.skippedHoldIDs.contains(hold.id)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: hold.isSkippable ? "arrow.triangle.2.circlepath" : "arrow.uturn.up")
                .font(.dsLabelS)
                .foregroundStyle(skipped ? p.textDim : p.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(hold.pattern.kind.title) · \(hold.pattern.fix)")
                    .font(.dsLabelBold)
                    .foregroundStyle(skipped ? p.textDim : p.text)
                    .strikethrough(skipped)
                if let entry = hold.entry {
                    Text(entry.label).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(skipped ? p.textDim : p.accent)
                    Text(entry.detail(inbound: hold.pattern.inboundCourseMag,
                                      outbound: hold.pattern.outboundCourseMag,
                                      turn: hold.pattern.turn))
                        .font(.system(size: 10)).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                } else if hold.magneticVariation == nil {
                    // Without the LOCAL variation, a true-track vs magnetic-course comparison can
                    // cross a sector boundary — so no entry is named, and the reason is stated.
                    Text("Entry unavailable — local magnetic variation unknown here")
                        .font(.system(size: 10)).foregroundStyle(p.textDim)
                } else {
                    // No arrival direction known — say so rather than name a sector we cannot justify.
                    Text("Entry depends on your arrival direction")
                        .font(.system(size: 10)).foregroundStyle(p.textDim)
                }
            }
            Spacer(minLength: 4)
            if hold.isSkippable {
                Button {
                    Haptics.impact(.light)
                    model.setApproachHold(hold.id, skipped: !skipped)
                } label: {
                    Text(skipped ? "FLY" : "SKIP").font(.dsLabelSBold)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill((skipped ? p.accent : p.textDim).opacity(0.20)))
                        .foregroundStyle(skipped ? p.accent : p.textDim)
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("hold-skip-\(hold.pattern.fix)")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(p.surface)
    }

    /// ITEM 34 — the field's frequencies, in the order they are used.
    ///
    /// ⚠️ The FIELD's, not the procedure's, and the wording says so. Measured: 1,628 of the 1,679
    /// airports with an approach frequency publish more than one, and only 0.8% of runway ends can be
    /// matched to a sectorized approach frequency — so picking one silently would be a choice made on
    /// the pilot's behalf with a 1-in-125 chance of being the right sector. Each entry shows its own
    /// published sectorization instead, and the pilot picks.
    @ViewBuilder private func comsRow() -> some View {
        let p = model.palette
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                Text("COMs · this field").font(.dsLabelS).foregroundStyle(p.textDim)
            }
            ForEach(model.approachComs, id: \.value) { c in
                HStack(spacing: 6) {
                    Text(c.label).font(.dsLabelSBold).foregroundStyle(p.accent)
                        .frame(width: 46, alignment: .leading)
                    Text(c.value).font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(p.text)
                    if !c.note.isEmpty {
                        Text(c.note.prefix(28)).font(.system(size: 10)).foregroundStyle(p.textDim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(p.surface)
        .accessibilityIdentifier("approach-coms")
    }

    /// ITEM 35 — the published missed approach, in flight order, ending at its hold.
    ///
    /// The sequence and the hold were already held on `ActiveApproach`; what was missing was seeing them
    /// as a SEQUENCE before the go-around rather than as a button and a separate list. Read-only: the
    /// MISSED control on the strip above is still the only thing that acts, and it still raises the
    /// one-tap confirmation rather than mutating the plan.
    @ViewBuilder private func missedSequenceRow(_ appr: ActiveApproach) -> some View {
        let p = model.palette
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.uturn.up").font(.dsLabelS).foregroundStyle(p.warn)
                Text("If you go missed").font(.dsLabelS).foregroundStyle(p.textDim)
            }
            HStack(spacing: 4) {
                ForEach(Array(appr.missedFixes.prefix(6).enumerated()), id: \.offset) { i, fix in
                    if i > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8)).foregroundStyle(p.textDim)
                    }
                    Text(fix).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(i == 0 ? p.warn : p.text)
                }
                if appr.missedFixes.count > 6 {
                    Text("+\(appr.missedFixes.count - 6)")
                        .font(.system(size: 10)).foregroundStyle(p.textDim)
                }
                Spacer(minLength: 0)
            }
            if let hold = appr.missedHold {
                Text("hold at \(hold.pattern.fix)"
                     + (hold.entry.map { " · \($0.label) entry" } ?? ""))
                    .font(.system(size: 10)).foregroundStyle(p.textDim)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(p.surface)
        .accessibilityIdentifier("missed-sequence")
    }

    /// THE BRIEF — the handful of facts read out loud before flying the approach, from data already on
    /// the device. Nothing here is fetched and nothing is inferred.
    ///
    /// Rows appear only when the value exists. Measured over the 5,983 runway ends with an instrument
    /// approach: touchdown-zone elevation and length are published on 100%, edge lights on 99.1%, a
    /// visual glideslope on 87.8%, but APPROACH lights on only 20.3% — so a dash in that row would read
    /// as "no approach lighting installed", which is a different and wrong statement. Absent is absent.
    @ViewBuilder private func briefRow(_ b: ApproachBrief) -> some View {
        let p = model.palette
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "list.clipboard").font(.dsLabelS).foregroundStyle(p.textDim)
                Text("Brief").font(.dsLabelS).foregroundStyle(p.textDim)
                Spacer(minLength: 4)
                if let m = b.minimum {
                    // The category is NAMED. A published minimum is per category and the app does not
                    // know the pilot's, so a bare number would invite reading someone else's.
                    Text("\(m.isDecisionAltitude ? "DA" : "MDA") \(m.altitudeFtMSL)′")
                        .font(.dsLabelSBold).foregroundStyle(p.accent)
                    Text("\(m.lineLabel) · Cat \(m.category.rawValue)")
                        .font(.system(size: 10)).foregroundStyle(p.textDim)
                } else {
                    Text("minima: read the plate").font(.system(size: 10)).foregroundStyle(p.textDim)
                }
            }
            // ITEM 43 — the lighting system DRAWN, when the app knows its layout. Falls back to the
            // decoded text (and then the raw acronym) when it does not, so an unrecognised or
            // non-standard installation is never given a picture of a system it is not.
            if !b.approachLights.isEmpty,
               ApproachLightingView.layout(for: b.approachLights) != nil {
                HStack(spacing: 8) {
                    ApproachLightingView(code: b.approachLights, palette: p).frame(width: 108)
                    Text(b.approachLights).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(p.textDim)
                    Spacer(minLength: 0)
                }
            }
            let facts = briefFacts(b)
            if !facts.isEmpty {
                Text(facts.joined(separator: "  ·  "))
                    .font(.system(size: 10)).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(p.surface)
        .accessibilityIdentifier("approach-brief")
    }

    /// The runway facts, each omitted when unpublished. Acronyms are DECODED where the app knows them
    /// and shown raw where it does not — a wrong expansion is worse than the code itself.
    private func briefFacts(_ b: ApproachBrief) -> [String] {
        var out: [String] = []
        if let len = b.runwayLengthFt { out.append("RWY \(b.runway) · \(Int(len))′") }
        if let tdze = b.touchdownZoneElevFt { out.append("TDZE \(Int(tdze))′") }
        if let hat = b.heightAboveTouchdownFt { out.append("\(hat)′ above TDZ") }
        if !b.approachLights.isEmpty {
            out.append(ApproachBrief.decodeApproachLights(b.approachLights) ?? b.approachLights)
        }
        if !b.vgsi.isEmpty { out.append(ApproachBrief.decodeVGSI(b.vgsi) ?? b.vgsi) }
        if !b.edgeLights.isEmpty { out.append("\(b.edgeLights.capitalized) edge lights") }
        assert(out.count <= 8, "briefFacts: unexpectedly many rows")
        return out
    }

    /// Change HOW the active approach is joined, without deactivating it and hunting for the plate.
    ///
    /// Being re-cleared onto a different feeder is the ordinary case: 6,613 approaches publish two or
    /// more transitions, and for 4,106 of them some transitions carry a course reversal and others do
    /// not — so this choice is what decides whether one is flown at all. That is why each row says what
    /// it commits you to rather than just naming the fix.
    ///
    /// Reads only `model.approachEntryOptions`, which was resolved once at activation. NO CIFP call may
    /// appear in this body: a Menu's content is built with its enclosing view, and this view re-evaluates
    /// many times a second in a live session.
    @ViewBuilder private func entryChooserRow(_ appr: ActiveApproach) -> some View {
        let p = model.palette
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch").font(.dsLabelS).foregroundStyle(p.textDim)
            Text("Join at").font(.dsLabelS).foregroundStyle(p.textDim)
            Spacer(minLength: 4)
            Menu {
                ForEach(model.approachEntryOptions) { opt in
                    Button {
                        Haptics.impact(.medium)
                        model.changeApproachEntry(to: opt.entry)
                    } label: {
                        // The published transition NAME is the label — it is what the plate prints and
                        // what a controller says. Where the fix actually flown differs (95 rows in the
                        // cycle do), the fix is named underneath rather than replacing the name.
                        Text(opt.entry == .vectors ? "Vectors to final" : opt.label)
                        if let says = entrySubtitle(opt) { Text(says) }
                        if opt.entry == appr.entry { Image(systemName: "checkmark") }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(appr.entry == .vectors ? "VECTORS" : appr.entry.label)
                        .font(.dsLabelSBold).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(p.accent.opacity(0.18)))
                .foregroundStyle(p.accent)
            }
            .accessibilityIdentifier("approach-entry-chooser")
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(p.surface)
    }

    /// What an entry commits the aircraft to, or nil when there is nothing trustworthy to say.
    ///
    /// ⚠️ `nil` must render NOTHING. A course reversal is published in two codings that never overlap —
    /// the hold in lieu (`HF`) and the plain procedure turn (`PI`) — and 848 approaches in the cycle use
    /// only the second. Printing "no course reversal" for a transition whose legs could not be read
    /// would be the app asserting something false about a published procedure.
    private func entrySubtitle(_ opt: ApproachEntryOption) -> String? {
        if opt.entry == .vectors { return "ATC vectors you onto the final approach course" }
        guard let reversal = opt.reversal.summary else { return nil }
        // Name the initial approach fix only when it is not already obvious — it is usually either the
        // transition's own name or the fix the reversal is at, and repeating it would be noise. It is
        // never phrased as a direct-to: the app routes to the transition NAME, which is what the
        // clearance says (see ApproachEntryOption.initialFix).
        guard let iaf = opt.initialFix, iaf != opt.label, !reversal.contains(iaf) else { return reversal }
        return "IAF \(iaf) · \(reversal)"
    }

    private func activeApproachStrip(_ appr: ActiveApproach) -> some View {
        let p = model.palette
        return HStack(spacing: 8) {
            Image(systemName: "paperplane.circle.fill").foregroundStyle(p.good)
            VStack(alignment: .leading, spacing: 1) {
                Text("Approach · \(appr.shortLabel)")
                    .font(.dsLabelBold).foregroundStyle(p.text).lineLimit(1)
                Text(appr.entry == .vectors ? "Vectors to final" : "Via \(appr.entry.label)")
                    .font(.system(size: 10)).foregroundStyle(p.textDim)
            }
            Spacer(minLength: 4)
            Button {
                Haptics.impact(.medium)
                model.armMissedApproach()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.up").font(.dsLabelSBold)
                    Text("MISSED").font(.dsLabelSBold)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(p.warn.opacity(0.22)))
                .foregroundStyle(p.warn)
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("missed-approach")
            Button { Haptics.impact(.light); model.clearActiveApproach() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(p.textDim)
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("clear-active-approach")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(p.surface)
        .transition(Self.barTransition)
    }

    /// Standby dims + disables this whole area (the top bar above it stays usable) and floats the Resume
    /// banner over it — on BOTH layouts. The overlay lives here, not on `transcriptArea`, because the
    /// transcript card only exists on the compact path; hanging standby off it meant entering standby on
    /// iPad (regular width) set `model.standby` but showed no Resume screen at all.
    @ViewBuilder private var homeArea: some View {
        Group {
            if hSize == .regular {
                FloatingCanvas(palette: model.palette).environmentObject(model)
            } else {
                // ⚠️ ON COMPACT WIDTH THIS IS THE MAP'S ENTIRE LOWER HALF. `transcriptArea` is a bare
                // TranscriptCard at a fixed 340pt, gated on NOTHING but the size class — the iPad widget
                // layout does not reach here, so hiding the transcript WIDGET leaves every iPhone tester
                // with a permanent transcript card on the EFB home screen.
                //
                // Keep the VStack's shape and drop only the child: `Spacer(minLength: 0)` already owns the
                // space, so the map simply goes full-bleed with no gap. `maxHeight: .infinity` is what
                // keeps the standby overlay applied below at full screen once the 340pt child is gone.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    if Features.transcription {
                        transcriptArea.frame(height: 340).padding(10)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(model.standby ? 0.4 : 1)
        .disabled(model.standby)
        // (The plate ✕ / opacity controls ride the plate itself — annotation views pinned to the
        //  plate's corners, managed by ChartMapView.reconcilePlate — not this screen-space layer.)
        .overlay { if model.standby { StandbyBanner().environmentObject(model) } }
        .animation(.easeInOut(duration: 0.2), value: model.standby)
    }

    /// Only surface the tapped-object bottom sheet on compact width; on regular it's a floating side panel.
    private var compactProbe: Binding<MapProbeResult?> {
        Binding(get: { hSize == .compact ? widgets.mapProbe : nil }, set: { widgets.mapProbe = $0 })
    }

    /// A strip shown while a coded procedure is drawn on the map — its name + a clear button.
    private func procedureStrip(_ proc: CIFPProcedure) -> some View {
        let p = model.palette
        return HStack(spacing: 8) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .foregroundStyle(Color(red: 0.16, green: 0.78, blue: 0.94))
            Text("\(proc.airport) · \(proc.name)").font(.dsLabelBold).foregroundStyle(p.text).lineLimit(1)
            Spacer(minLength: 4)
            Button { Haptics.impact(.light); model.previewedProcedure = nil } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(p.textDim)
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("clear-procedure")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(p.surface)
        .transition(Self.barTransition)
    }

    /// The approach's PROFILE — the side-on picture with the aircraft in it.
    ///
    /// In the top chrome with the other approach state, not floating over the map, because it is read
    /// while flying the approach and a strip cannot be covered by a card or panned off screen. Collapsed
    /// by default on compact width, where 132 points of chart is most of the screen.
    ///
    /// Once a second, because the airplane in it stops being current when the fixes stop, and nothing sends a
    /// message about a fix that did not come.
    private func approachProfileStrip(_ profile: ApproachProfile) -> some View {
        TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 1)) { _ in
            approachProfileNow(profile)
        }
        .transition(Self.barTransition)
    }

    @ViewBuilder private func approachProfileNow(_ profile: ApproachProfile) -> some View {
        let threshold = AppModel.landingThreshold(airport: profile.airport,
                                                  runway: model.activeApproach?.runway ?? "")?.coord
        // Drawn in every GPS state and marked by `profileFixMark`. This used to go blank on a poor fix,
        // which took the picture away in the middle of an approach.
        let alt = model.gpsReadout.altitudeFtMSL.flatMap { $0.isFinite ? $0 : nil }
        let along = model.presentPosition.flatMap { profile.position(of: $0, altitudeFtMSL: alt ?? 0, threshold: threshold) }
        let pos = alt == nil ? nil : along
        // ITEM 32: the NOT-AUTHORISED annotation, placed at the station it applies to. A missing or
        // old temperature keeps the mark and says so (see ApproachProfile.naAnnotations).
        let annotations = profile.naAnnotations(temperatureC: metars.metar(profile.airport)?.currentTempC(),
                                                baroVNAVLimitC: model.activeBaroVNAVLimitC())
        VStack(spacing: 0) {
            ApproachProfileView(profile: profile, position: pos, fixMark: along == nil ? .good : model.profileFixMark,
                                terrain: model.approachProfileTerrain,
                                annotations: annotations)
                .environmentObject(model)
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(model.palette.surface)
    }

    /// The live engine-out engagement: which field the NRST DIRECT committed to, how far it is NOW,
    /// and the frequency to call — with the one-tap undo that replaces the confirm alert the
    /// emergency path deliberately skips. Restore puts back the EXACT pre-engage plan; End keeps the
    /// direct-to and just retires the strip.
    private func nrstEngagedStrip(_ eng: NRSTEngagement) -> some View {
        let p = model.palette
        let liveDistance = model.presentPosition.map { Geo.nmBetween($0, eng.coord) }
        let liveBearing = model.presentPosition.map { Geo.bearing($0, eng.coord) }
        let subtitle: String = {
            var parts = [eng.name.capitalized]
            if let age = model.gpsLastKnownAge { parts = ["From last GPS position \(age) ago"] }
            if let d = liveDistance, let b = liveBearing {
                parts.append(String(format: "%.1f NM · %03.0f°T", d, b))
            }
            if let f = eng.frequencyLine { parts.append(f) }
            return parts.joined(separator: " · ")
        }()
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(p.bad)
            VStack(alignment: .leading, spacing: 1) {
                Text("ENGINE OUT — DIRECT \(eng.displayIdent)").font(.dsHeadline).foregroundStyle(p.bad).lineLimit(1)
                Text(subtitle).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { Haptics.impact(.light); model.restoreNRSTPlan() } label: {
                Text("Restore plan").font(.dsLabelBold).foregroundStyle(p.textDim)
                    .padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("nrst-restore")
            // "Keep", not "End": this retires the strip and GIVES UP the undo, leaving the direct-to
            // flown. Labelling that "End" read like ending the emergency mode and putting things back.
            Button { Haptics.impact(.light); model.endNRST() } label: {
                Text("Keep").font(.dsLabelBold).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(p.bad))
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("nrst-end")
            .accessibilityLabel("Keep flying direct to \(eng.displayIdent) and dismiss this strip")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(p.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(p.bad.opacity(0.6)).frame(height: 1) }
        .transition(Self.barTransition)
        .accessibilityIdentifier("nrst-engaged")
    }

    /// One-tap EFB suggestion parsed from a controller clearance addressed to the pilot's aircraft
    /// (Phase 4, suggest-and-confirm). Accept applies it via the existing mutators; Dismiss clears it.
    /// Nothing changes until a tap.
    private func efbSuggestionBanner(_ sug: EFBSuggestion) -> some View {
        let p = model.palette
        return HStack(spacing: 10) {
            Image(systemName: "sparkles").font(.callout).foregroundStyle(p.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(sug.title).font(.dsHeadline).foregroundStyle(p.text).lineLimit(1)
                Text(sug.source).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { Haptics.impact(.light); model.dismissEFBSuggestion() } label: {
                Text("Dismiss").font(.dsLabelBold).foregroundStyle(p.textDim)
                    .padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("efb-dismiss")
            Button { model.acceptEFBSuggestion() } label: {
                Text("Accept").font(.dsLabelBold).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(p.accent))
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("efb-accept")
            // One-tap hand-off: accept the amendment AND load the amended route into ForeFlight
            // (offline URL scheme). Only offered when the integration is on and ForeFlight is
            // installed; skipped when accepting turns out not to change the plan.
            if model.offersForeFlight {
                Button { model.acceptEFBSuggestionSendingToForeFlight() } label: {
                    Text("Accept ➔ ForeFlight").font(.dsLabelBold).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(p.accent))
                }
                .buttonStyle(.plainHaptic).accessibilityIdentifier("efb-accept-foreflight")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(p.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(p.accent.opacity(0.5)).frame(height: 1) }
        .transition(Self.barTransition)
        .accessibilityIdentifier("efb-suggestion")
    }

    /// Satellite-observed hazards near the filed route or ownship (NASA EONET). Details opens the
    /// hits in the tap-to-identify flow; X mutes exactly these events until the plan changes. NOT a
    /// NOTAM substitute — the copy says so, and the detail card repeats it.
    private func hazardBanner(_ hz: HazardAlert) -> some View {
        let p = model.palette
        let lead = hz.routeHits.first ?? hz.vicinityHits.first
        let total = hz.routeHits.count + hz.vicinityHits.count
        let headline: String = {
            guard let lead else { return "Hazards nearby" }
            let place = hz.routeHits.isEmpty ? "within \(Int(HazardCorridor.vicinityNm)) nm of you"
                                             : "\(Int(lead.distanceNm.rounded())) nm from route"
            let more = total > 1 ? " (+\(total - 1) more)" : ""
            return "\(lead.category.label) “\(lead.title)” — \(place)\(more)"
        }()
        return HStack(spacing: 10) {
            Image(systemName: lead?.category.glyph ?? "flame.fill")
                .font(.callout)
                .foregroundStyle(Color(uiColor: HazardAnnotation.tint(lead?.category ?? .wildfires)))
            VStack(alignment: .leading, spacing: 1) {
                Text(headline).font(.dsHeadline).foregroundStyle(p.text).lineLimit(1)
                if !hz.vicinityHits.isEmpty, let old = model.lastPositionNote() {
                    Text("\(old). Measured from there.").font(.dsLabelS).foregroundStyle(p.warn).lineLimit(1)
                }
                Text("Satellite-observed (NASA EONET) · not an official NOTAM")
                    .font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { Haptics.impact(.light); model.showHazardAlertDetails() } label: {
                Text("Details").font(.dsLabelBold).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(p.accent))
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("hazard-details")
            Button { Haptics.impact(.light); model.dismissHazardAlert() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(p.textDim)
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("hazard-dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(p.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(uiColor: HazardAnnotation.tint(lead?.category ?? .wildfires)).opacity(0.5)).frame(height: 1)
        }
        .transition(Self.barTransition)
        .accessibilityIdentifier("hazard-banner")
    }

    /// The live transcript card at the bottom of the compact (iPhone) layout. Standby dimming and the
    /// Resume banner are applied one level up in `homeArea` so they cover the iPad layout too.
    private var transcriptArea: some View {
        TranscriptCard()
    }
}

// MARK: - Heading bar

/// The heading bar is the console's control surface: it toggles the collapsible strips (input,
/// diagnostics, flight plan, Stratux) in and out, picks the screen theme, and holds the single
/// Start/Stop power button. Icons run ~10% larger with ~15% more spacing than before (easier to hit
/// on a bumpy flight deck) and every button gives a light haptic tap. On iPhone the brand collapses
/// to the logo alone so the larger control icons fit one row; the wordmark returns on iPad.
struct TopBar: View {
    @EnvironmentObject var model: AppModel
    /// Observed, not reached through `model`: the emergency button's lit state is derived from
    /// whether the NRST panel is actually up, and a nested ObservableObject does not republish its
    /// parent — without this subscription the button would stay lit after the panel's own ✕ closes it.
    @EnvironmentObject var widgets: WidgetStore
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var updates = AppUpdateChecker.shared

    // Centralized sizing so the whole bar scales together (the "bigger + roomier" ask).
    private let iconSize: CGFloat = 19        // ~+10% over the old 15–17pt icons
    private let hit = CGSize(width: 30, height: 30)

    /// ⚠️ THIS BAR DOES NOT FIT ON AN iPhone, AND DID NOT BEFORE THE DATA-ACTIVITY ICON.
    ///
    /// Measured (NSHostingView intrinsicContentSize of the EFB-only bar): 406pt incompressible with
    /// the clock at zero, 451.5pt ideal. The widest iPhone in portrait is 440pt and the narrowest
    /// supported is 375pt, so it was already over budget everywhere — and it overflows by BLEEDING
    /// OFF BOTH EDGES. There is no `.clipped()`, and `.background(p.surface)` is sized to the
    /// overflowing content, so the opaque bar runs off-screen with the controls: at 375pt the
    /// Settings gear and the brand mark each lose 4.5pt with nothing on screen saying so. A
    /// half-off-screen button is also a half-size tap target, which is worse than a hidden one
    /// because it still looks present.
    ///
    /// Three things give the eighth control its room, in order of what is least missed:
    ///   * the clock and the brand mark are dropped at compact width (below),
    ///   * the GAPS tighten from 14pt to 8pt here.
    ///
    /// The gaps, not `hit`. Shrinking the 30pt targets would spend the exact ergonomics this bar was
    /// sized for ("bigger + roomier", for a bumpy flight deck); shrinking the air between them costs
    /// nothing a finger can feel. Measured result at 375pt: 358pt, inside the width with room spare.
    private var barSpacing: CGFloat { hSize == .compact ? 8 : 14 }

    var body: some View {
        let p = model.palette
        HStack(spacing: 0) {
            brand(p)
            Spacer(minLength: 8)
            // Zulu + local, left of the controls. Sits in the bar rather than a widget because it
            // is the one readout that is true regardless of what the map is doing.
            //
            // REGULAR WIDTH ONLY, because at compact width it is not a readout at all. `compact:`
            // removes the local-time ROW; it does nothing to the Zulu row's width, and measurement
            // showed the clock being squeezed to 2.00pt at 375pt — both Texts truncated away, 2pt of
            // HStack spacing left — and to a mid-truncated "00…" at 440pt. It has been showing
            // nothing on every iPhone; this stops pretending otherwise and spends the space on
            // controls that work.
            if hSize == .regular {
                BarClock(compact: false)
                    .padding(.trailing, 10)
            }
            HStack(spacing: barSpacing) {
                // Only 2 of this bar's 10 controls are transcription — the input toggle here and the
                // PowerButton below. Everything else (flight bag, map search, layers, widgets, theme,
                // record, settings, emergency) is EFB and must stay, so the bar itself is NOT gated.
                if Features.transcription {
                    toggle(p, "slider.horizontal.3", on: model.showInputBar,
                           id: "input-toggle", label: "Input controls") { model.showInputBar.toggle() }
                }
                flightPlanToggle(p)   // briefcase — the ForeFlight-style flight-plan strip
                iconButton(p, "magnifyingglass", id: "map-search", label: "Search") { Haptics.impact(.light); model.showMapSearch = true }
                MapLayersMenu(iconSize: iconSize).foregroundStyle(p.text)   // base map + overlays
                WidgetsMenu(iconSize: iconSize).foregroundStyle(p.text)     // show/hide floating widgets
                ThemeMenu()
                RecordButton()          // ⏺ record flight → breadcrumb + logbook (blinks while recording)
                // The ONLY caller of AppModel.start(), and therefore the only way an audio session is
                // ever activated. With it gone the `audio` background mode and the microphone permission
                // become unreachable, which is what lets the EFB beta drop both from the Info.plist
                // (see Core/Features.swift and TranscriptionGateTests). RecordButton above is NOT this —
                // that records a flight track to the logbook and is EFB.
                if Features.transcription {
                    PowerButton()
                }
                // Next to Settings, because that is where it used to live: the pilot who learned
                // "Settings → Data activity" finds it one slot earlier. Ungated — it is EFB.
                DataActivityButton(iconSize: iconSize)
                iconButton(p, "gearshape.fill", id: "settings-button", label: "Settings") {
                    model.showSettings = true
                }
                // No logo to carry the mark here. Drawn over the gear, so the bar grows by nothing.
                .overlay(alignment: .topTrailing) {
                    if hSize == .compact, updates.offer != nil {
                        AppUpdateMark(palette: p, size: 12).offset(x: 1, y: -1).allowsHitTesting(false)
                    }
                }
                .accessibilityValue(updates.offer != nil ? "Update available" : "")
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in if phase == .active { updates.check() } }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(p.surface)
    }

    // MARK: brand

    @ViewBuilder private func brand(_ p: Palette) -> some View {
        HStack(spacing: 10) {
            // The logo does nothing until there is an update to tell of. At compact width the
            // wordmark beside it is already hidden, and the 40pt the mark occupies is the cheapest
            // 40pt available — it buys the data-activity control its place without costing a
            // control, a readout or a tap target. The emergency arm stays: it is not decoration.
            if hSize == .regular {
                BrandMarkButton(palette: p)
            }
            // Wordmark + subtitle only where there's room (iPad / regular width). On iPhone the logo
            // stands alone so the larger control icons fit one row.
            if hSize == .regular {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Obelisk").font(.dsHeadline).foregroundStyle(p.text)
                    // The masthead states the product's purpose on every iPad launch, so in the EFB-only
                    // build it would be the most prominent piece of hidden-feature copy in the app.
                    Text(Features.transcription ? "On-device ATC transcription" : "Electronic flight bag")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
            emergencyButton(p)
        }
    }

    /// THE one-tap engine-out arm — singular since the map's duplicate was removed — parked beside
    /// the logo because that corner is the only piece of chrome that is on screen on every tab and
    /// never scrolls, moves or hides behind a menu. That property is also what lets the map-controls
    /// toggle now genuinely clear the map: the pilot's display preference can no longer collide with
    /// keeping an emergency aid reachable, because the aid is not on the map any more.
    ///
    /// One press: show the map, light the off-field landability + glide-energy layers, and bring the
    /// nearest-airport panel to the front. It ARMS ONLY — pressing it twice re-arms, it never undoes,
    /// the same rule the map's NRST button documents. Stand down is a LONG press, a gesture a startled
    /// hand does not produce by accident.
    ///
    /// The lit state is DERIVED from whether those things are actually on, so shutting the panel or a
    /// layer un-lights the button instead of leaving it claiming a state that has already gone.
    @ViewBuilder private func emergencyButton(_ p: Palette) -> some View {
        let compact = hSize == .compact
        let armed = model.emergencyArmed(compact: compact, widgets: widgets)
        // `p.bad` rather than a literal red: on the Night theme the whole palette is red-only
        // emission, and a hardcoded alert colour would be the one thing on screen breaking the dark
        // adaptation the theme exists to protect.
        //
        // NOT a `Button`. A Button still fires its action when a long press ends over it, so the
        // stand-down below ran and the arm immediately undid it — the control could not be switched
        // off at all. `onTapGesture` + `onLongPressGesture` resolve exclusively: a long press fires
        // the long press and nothing else. The button TRAIT is added back for VoiceOver and for the
        // UI test, both of which should still see this as a button, because it is one.
        // ⚠️ "NRST", NOT A WARNING TRIANGLE, AND IT IS NOW THE ONLY ONE. The map carried a second,
        // identical control (`MapChrome.nrstButton`) that armed the same thing; the pilot reported
        // them as duplicates and asked for one, in this bar. NRST is the label every panel-mount GPS
        // has used for decades — a triangle says "something is wrong", which is not what a pilot is
        // choosing when they press it; they are asking where to put the airplane down.
        //
        // ⚠️ IT IS 44pt WIDE, ON A BAR THIS FILE ALREADY DOCUMENTS AS OVER BUDGET. Measured, the
        // EFB-only compact bar is ~358pt of the 402pt iPhone 17 Pro window, so the 14pt this adds
        // over the old 30pt glyph still fits — with about 30pt to spare on the narrowest supported
        // 375pt phone. A word is worth that; another control in this bar would not be.
        Text("NRST")
            .font(.dsLabelSBold)
            .foregroundStyle(armed ? p.bg : p.bad)
            .frame(width: 44, height: hit.height)
            .background(armed ? p.bad : p.bad.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                .stroke(p.bad.opacity(armed ? 0 : 0.55), lineWidth: DS.Stroke.control))
            .contentShape(Rectangle())
            .onTapGesture {
                Haptics.impact(.rigid)
                model.armEmergency(compact: compact)
            }
            .onLongPressGesture(minimumDuration: 0.8) {
                guard model.emergencyArmed(compact: compact, widgets: widgets) else { return }
                Haptics.impact(.medium)
                model.standDownEmergency(compact: compact)
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            // The identifier stays `emergency-button` although the label now reads NRST: it names
            // what the control DOES (arms the engine-out aids), nine UI-test sites depend on it, and
            // the map's `map-nrst` is gone, so there is no longer a second id to confuse it with.
            .accessibilityIdentifier("emergency-button")
            .accessibilityLabel("NRST — nearest airports")
            .accessibilityValue(armed ? "Armed" : "Off")
            .accessibilityHint("Shows the nearest airports ranked by engine-out glide, and the off-field landability layers. Press and hold to stand down.")
            .accessibilityAction { model.armEmergency(compact: compact) }
    }

    // MARK: heading buttons

    /// A strip-toggle icon: tints accent + gets a soft fill while its strip is open, and animates the
    /// strip in/out (the withAnimation here is what drives the drop-down reveal + transcript reflow).
    private func toggle(_ p: Palette, _ symbol: String, on: Bool, id: String, label: String,
                        _ action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            withAnimation(.easeInOut(duration: 0.22)) { action() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: hit.width, height: hit.height)
                .foregroundStyle(on ? p.accent : p.textDim)
                .background(on ? p.accent.opacity(0.16) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// A plain icon action button (no toggle state) — e.g. Settings.
    private func iconButton(_ p: Palette, _ symbol: String, id: String, label: String,
                            _ action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: hit.width, height: hit.height)
                .foregroundStyle(p.textDim)
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }

    /// Flight-plan strip toggle — lives on the briefcase (per the brief), keeping the stale ⚠ badge.
    private func flightPlanToggle(_ p: Palette) -> some View {
        let on = model.showFlightPlanBar
        return Button {
            Haptics.impact(.light)
            withAnimation(.easeInOut(duration: 0.22)) { model.showFlightPlanBar.toggle() }
        } label: {
            Image(systemName: "briefcase.fill")
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: hit.width, height: hit.height)
                .foregroundStyle(on ? p.accent : p.textDim)
                .background(on ? p.accent.opacity(0.16) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(alignment: .topTrailing) {
                    if model.flightPlan?.isStale == true {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9)).foregroundStyle(p.warn)
                            .offset(x: 1, y: -1)
                    }
                }
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("flight-bag-button")
        .accessibilityLabel("Flight plan")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// Stratux strip toggle — the icon itself is tinted by live link health (idle/connecting/
    /// connected/error) so the connection state reads at a glance from the heading bar.
    private func stratuxToggle(_ p: Palette) -> some View {
        let on = model.showStratuxBar
        return Button {
            Haptics.impact(.light)
            withAnimation(.easeInOut(duration: 0.22)) { model.showStratuxBar.toggle() }
        } label: {
            Image(systemName: "dot.radiowaves.up.forward")
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: hit.width, height: hit.height)
                .foregroundStyle(stratuxTint(p))
                .background(on ? p.accent.opacity(0.16) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("stratux-toggle")
        .accessibilityLabel("Stratux strip")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// Stratux icon colour — live link health when the always-on link is enabled, neutral otherwise.
    private func stratuxTint(_ p: Palette) -> Color {
        guard model.stratuxEnabled else { return model.showStratuxBar ? p.accent : p.textDim }
        switch model.stratuxStatus {
        case .idle:       return p.textDim
        case .connecting: return p.warn
        case .connected:  return p.good
        case .error:      return p.bad
        }
    }
}

// MARK: - Theme menu

/// Screen-colour picker collapsed into a single heading-bar dropdown (was a 3-button inline switcher)
/// — the label is the current theme's glyph; the menu offers all three. Keeps the `theme-*` ids so
/// the theme UI test still drives it (after opening the menu).
struct ThemeMenu: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        Menu {
            ForEach(AppTheme.allCases) { theme in
                Button {
                    Haptics.impact(.light)
                    model.theme = theme
                } label: {
                    Label(theme.label, systemImage: theme.symbol)
                }
                .accessibilityIdentifier("theme-\(theme.rawValue)")
            }
        } label: {
            Image(systemName: model.theme.symbol)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 30, height: 30)
                .foregroundStyle(p.textDim)
        }
        .accessibilityIdentifier("theme-menu")
        .accessibilityLabel("Screen color")
    }
}

// MARK: - Power button (Start / Stop / long-press Standby)

/// The one control that runs the app: tap to Start/Stop capture, touch-and-hold for low-power
/// Standby. Colour-coded by state (accent = ready to start, amber = connecting, red = live/stop) —
/// the same at-a-glance colour idea the old Start/Stop button used. `accessibilityLabel` stays
/// "Start"/"Stop" so the run-toggle UI test keeps working.
struct PowerButton: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        let running = model.isRunning
        let (bg, symbol): (Color, String) = {
            switch model.status {
            case .connecting, .starting: return (p.warn, "power")
            case .live:                  return (p.bad, "stop.fill")
            default:                     return (p.accent, "play.fill")
            }
        }()
        return Image(systemName: symbol)
            .font(.system(size: 18, weight: .bold))
            .frame(width: 40, height: 32)
            .background(bg)
            .foregroundStyle(p.bg)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .onTapGesture {
                Haptics.impact(.medium)
                running ? model.stop() : model.start()
            }
            .onLongPressGesture(minimumDuration: 0.5) {
                Haptics.impact(.rigid)
                model.enterStandby()
            }
            .accessibilityIdentifier("start-stop-button")
            .accessibilityLabel(running ? "Stop" : "Start")
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Touch and hold for standby")
    }
}

// MARK: - Collapsible strips
//
// The old swipeable carousel is gone: its three pages are now independent strips, each toggled by a
// heading-bar icon and rendered directly in the console VStack (see `ConsoleView.body`). Diagnostics
// reuses `StatusBar` verbatim; `FlightPlanBar` and `StratuxBar` are the former carousel pages resized
// to sit as strips; `InputBar` is the source/controls half of the old controls bar.

private extension View {
    /// A 1pt bottom rule so stacked heading-bar strips read as distinct rows.
    func barSeparator(_ p: Palette) -> some View {
        overlay(alignment: .bottom) { Rectangle().fill(p.border).frame(height: 1) }
    }
}

// MARK: - Diagnostics strip (pills + badges)

struct StatusBar: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                StatusPill(label: "Performance check",
                           state: model.proofOfLife == nil ? .idle : (model.proofOfLife?.passed == true ? .good : .bad))
                StatusPill(label: "Stream", state: streamState)
                Badge(text: "device · \(model.deviceLabel)")
                Badge(text: "model · \(model.activeModelLabel)")
                Badge(text: "src · \(model.modelSource)")
                if let s = model.measuredSpeed { Badge(text: String(format: "%.1f× real-time", s)) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(p.bg)
        .barSeparator(p)
        .accessibilityIdentifier("diagnostics-bar")
    }

    private var streamState: StatusPill.State {
        switch model.status {
        case .live: return .good
        case .connecting, .starting: return .pending
        case .error: return .bad
        default: return .idle
        }
    }
}

struct StatusPill: View {
    enum State { case good, warn, bad, idle, pending }
    @EnvironmentObject var model: AppModel
    let label: String
    let state: State

    var body: some View {
        let p = model.palette
        HStack(spacing: 6) {
            Circle().fill(color(p)).frame(width: 8, height: 8)
            Text(label).font(.dsLabel).foregroundStyle(p.text)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(p.surface)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(p.border, lineWidth: 1))
    }

    private func color(_ p: Palette) -> Color {
        switch state {
        case .good: return p.good
        case .warn: return p.warn
        case .bad: return p.bad
        case .pending: return p.warn
        case .idle: return p.textDim
        }
    }
}

struct Badge: View {
    @EnvironmentObject var model: AppModel
    let text: String
    var body: some View {
        let p = model.palette
        Text(text)
            .font(.caption2.monospaced()).foregroundStyle(p.textDim)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(p.surfaceAlt)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(p.border, lineWidth: 1))
    }
}

/// Compact live status for the Stratux link: connecting / linked (with GPS fix + sat count + traffic
/// count) / error. Only meaningful while the Stratux source is running; idle otherwise.
struct StratuxStatusChip: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        let (text, color): (String, Color) = {
            switch model.stratuxStatus {
            case .idle:        return ("Stratux idle", p.textDim)
            case .connecting:  return ("Linking…", p.warn)
            case .connected:
                let tfc = "\(model.aircraft.count) tfc"
                if let g = model.stratuxGPS, g.hasFix {
                    return ("\(g.fixLabel) · \(g.satellites) sat · \(tfc)", p.good)
                }
                return ("Linked · acquiring GPS · \(tfc)", p.good)
            case .error(let m): return ("Stratux: \(m)", p.bad)
            }
        }()
        return HStack(spacing: 5) {
            Image(systemName: "dot.radiowaves.up.forward").font(.dsLabelS)
            Text(text).font(.dsLabelS).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
        .accessibilityIdentifier("stratux-status")
    }
}

// MARK: - Flight-plan strip

/// THE flight-plan editor — a ForeFlight-style FPL panel as a collapsible strip (briefcase toggle):
/// aircraft + altitude boxes on the left, the free-form route field with live colour-coded entity
/// chips in the middle (airports purple-pink, VORs green, RNAV/GPS fixes blue, airways amber),
/// actions on the right, and the DIST/ETE/ETA/FUEL/WIND trip overview beneath. Edits commit LIVE
/// (debounced) to `AppModel.flightPlan` — there is no Save button, so Send-to-ForeFlight always
/// sends exactly what's on screen. Replaces the old flight-bag popup editor and flight-plan widget.
struct FlightPlanBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var metars: MetarStore
    @EnvironmentObject var downloads: ModelDownloadManager
    @Environment(\.horizontalSizeClass) private var hSize

    // Strip-local editing state, reconciled with the model on every plan change — see
    // `reconcileWithModel` for who wins when a clearance lands while the pilot is typing.
    @State private var routeText = ""
    @State private var altitudeText = ""
    @State private var alternateText = ""
    @State private var editingAircraft: AircraftProfile?
    @State private var showHangar = false
    @State private var confirmClear = false
    @State private var showGlideGaps = false
    @State private var showBriefing = false
    @State private var fplURL: URL?
    @State private var showFPLImporter = false
    @State private var commitTask: Task<Void, Never>?
    @FocusState private var routeFocused: Bool
    @FocusState private var altitudeFocused: Bool
    @FocusState private var alternateFocused: Bool

    /// Debounce for live route commits — long enough to type between fixes, short enough that the
    /// plan (grounding, map, Send) is current the moment the pilot pauses.
    static let commitDelayNS: UInt64 = 800_000_000

    private var contextReady: Bool {
        if case .ready = downloads.state(ModelCatalog.llm.id) { return true }
        return ModelStore.isReady(ModelCatalog.llm)
    }

    var body: some View {
        let p = model.palette
        Group {
            if hSize == .compact { compactContent(p) } else { regularContent(p) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.bg)
        .barSeparator(p)
        // ⚠️ `.contain` FIRST, or the strip's identifier is pushed down onto every control inside it.
        // Without it `plan-route`, `plan-altitude`, `plan-glide-exposure` and the rest all answered to
        // "flight-plan-bar", so no UI test could target a single control in this strip — the
        // screenshot test's fallback to the bar's own identifier is what hid it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flight-plan-bar")
        .onAppear { syncFromModel() }
        .onChange(of: model.flightPlan) { old, new in reconcileWithModel(routeMoved: !Self.sameRoute(old, new)) }
        .onChange(of: routeText) { _, text in scheduleRouteCommit(text) }
        .onChange(of: routeFocused) { _, focused in if !focused { commitRouteNow() } }
        .onChange(of: altitudeFocused) { _, focused in if !focused { commitAltitude() } }
        .onChange(of: alternateFocused) { _, focused in if !focused { commitAlternate() } }
        .task(id: model.flightPlan) { fplURL = await model.writeFPLFile() }
        .sheet(item: $editingAircraft) { AircraftSheet(profile: $0).environmentObject(model) }
        // The hangar supplies no chrome of its own (Settings pushes it), so the stack + Done are here.
        .sheet(isPresented: $showHangar) {
            NavigationStack {
                AircraftHangarView().environmentObject(model)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showHangar = false }
                        }
                    }
            }
            .tint(model.palette.accent)
            .preferredColorScheme(model.theme.colorScheme)
        }
        // The turn-back prompt banner asks this strip to open the editor (it owns the sheet). A task
        // keyed on the flag runs on appear too, so a strip opened BY the banner still answers it.
        .task(id: model.requestTurnbackEdit) {
            guard model.requestTurnbackEdit else { return }
            model.requestTurnbackEdit = false
            if let a = model.turnbackPromptAircraft ?? model.selectedAircraft { editingAircraft = a }
        }
        .alert("Clear flight plan?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { model.flightPlan = nil }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the route, altitude, and loaded procedures. Saved aircraft are kept.")
        }
    }

    /// iPad / regular width — the ForeFlight FPL arrangement: boxes left, route center, actions right.
    private func regularContent(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 6) {
                    aircraftChip(p)
                    altitudeBox(p)
                    alternateBox(p)
                }
                .frame(width: 150)
                centerColumn(p)
                rightColumn(p)
            }
            statsRow(p)
        }
    }

    /// iPhone / compact width — the same pieces stacked so nothing clips at 320–430pt.
    private func compactContent(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                aircraftChip(p)
                altitudeBox(p)
                alternateBox(p)
            }
            centerColumn(p)
            HStack(spacing: 10) {
                Spacer(minLength: 4)
                actionIcons(p)        // ForeFlight is one of these now, not a capsule of its own
            }
            ScrollView(.horizontal, showsIndicators: false) { statsRow(p) }
        }
    }

    // MARK: left column — aircraft + altitude (the ForeFlight boxes)

    /// The callsign box: shows the filed aircraft; tapping picks another saved aircraft or adds one.
    private func aircraftChip(_ p: Palette) -> some View {
        Menu {
            ForEach(model.aircraftProfiles) { profile in
                Button {
                    Haptics.impact(.light)
                    model.selectAircraft(profile)
                } label: {
                    Label(profile.displayLine,
                          systemImage: model.selectedAircraft?.id == profile.id ? "checkmark" : "airplane")
                }
            }
            if !model.aircraftProfiles.isEmpty { Divider() }
            Button { editingAircraft = AircraftProfile() } label: {
                Label("Add aircraft…", systemImage: "plus")
            }
            .accessibilityIdentifier("aircraft-add")
            if let selected = model.selectedAircraft {
                Button { editingAircraft = selected } label: {
                    Label("Edit \(selected.callsign)…", systemImage: "pencil")
                }
                .accessibilityIdentifier("aircraft-edit-selected")
            }
            // ⚠️ THE REASON THIS ENTRY EXISTS. "Edit …" above reaches the FILED airplane only, so
            // every other one in the hangar could be edited solely by selecting it first — and
            // selecting rewrites the plan's callsign and type. Correcting a landing distance meant
            // changing the flight plan. This opens the hangar, which edits without filing.
            if !model.aircraftProfiles.isEmpty {
                Button { showHangar = true } label: {
                    Label("Manage aircraft…", systemImage: "airplane.circle")
                }
                .accessibilityIdentifier("aircraft-manage")
            }
        } label: {
            box(p) {
                HStack(spacing: 6) {
                    Image(systemName: "airplane").font(.dsLabelS).foregroundStyle(p.textDim)
                    Text(model.flightPlan?.callsign.isEmpty == false
                         ? model.flightPlan!.callsign : "Aircraft")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(model.flightPlan?.callsign.isEmpty == false ? p.text : p.textDim)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
            // ⚠️ THE LABEL HAS TO BE COLLAPSED HERE, NOT ON THE MENU. A Menu whose label is a
            // multi-view container keeps its children as separate accessibility elements, and the
            // identifier and label applied outside land on a group that is never exposed: this
            // control shipped announcing NOTHING to VoiceOver, and appeared in the hierarchy as an
            // unlabelled button. The icon-only menus beside it work because their label is a single
            // Image. Found by a UI test that could not reach the aircraft sheet at all.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Aircraft")
            .accessibilityIdentifier("plan-aircraft")
        }
        .accessibilityIdentifier("plan-aircraft")
        .accessibilityLabel("Aircraft")
    }

    /// The cruise-altitude box, e.g. "16000 ft". Commits on focus loss / collapse / Send (the
    /// number pad has no return key, so there is no submit event to hook).
    private func altitudeBox(_ p: Palette) -> some View {
        box(p) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.forward").font(.dsLabelS).foregroundStyle(p.textDim)
                TextField("Altitude", text: $altitudeText)
                    .textFieldStyle(.plain).keyboardType(.numberPad)
                    .font(.caption.weight(.semibold).monospaced())
                    .focused($altitudeFocused)
                    .accessibilityIdentifier("plan-altitude")
                Text("ft").font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
    }

    /// The alternate-airport box (the plan's `alternate` — grounding + the old editor's field).
    private func alternateBox(_ p: Palette) -> some View {
        box(p) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").font(.dsLabelS).foregroundStyle(p.textDim)
                TextField("Alternate", text: $alternateText)
                    .textFieldStyle(.plain).autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
                    .font(.caption.weight(.semibold).monospaced())
                    .focused($alternateFocused)
                    .onSubmit { commitAlternate() }
                    .accessibilityIdentifier("plan-alternate")
            }
        }
    }

    // MARK: center — the free-form route field + live entity chips

    private func centerColumn(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            box(p) {
                HStack(spacing: 6) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                    TextField("Route — e.g. KMSP GEP KAMMA KORD", text: $routeText)
                        .textFieldStyle(.plain).autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .font(.caption.weight(.semibold).monospaced())
                        .focused($routeFocused)
                        .onSubmit { commitRouteNow() }
                        .accessibilityIdentifier("plan-route")
                    if !routeText.isEmpty || model.flightPlan != nil {   // clearable even when only
                        Button { Haptics.impact(.light); confirmClear = true } label: {  // altitude/procedures remain
                            Image(systemName: "xmark.circle.fill").font(.dsLabel).foregroundStyle(p.textDim)
                        }
                        .buttonStyle(.plainHaptic).accessibilityIdentifier("plan-clear")
                    }
                }
            }
            chipsRow(p)
        }
    }

    /// The recognized entities of the committed plan as colour-coded pills (the ForeFlight look) +
    /// any loaded SID/STAR/approach as clearable chips. Recognition is `RouteLeg.classify` — KXXX
    /// airports, 3-letter VORs, 5-letter fixes, letter+digit airways — applied as soon as a commit
    /// lands (typing pause / return / focus loss).
    private func chipsRow(_ p: Palette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                if let fp = model.flightPlan {
                    ForEach(Array(fp.fullRoute.enumerated()), id: \.offset) { i, leg in
                        if i > 0 {
                            Image(systemName: "chevron.compact.right")
                                .font(.dsLabelS).foregroundStyle(p.textDim.opacity(0.5))
                        }
                        Text(leg.ident)
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(legColor(leg.kind, p))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(legColor(leg.kind, p).opacity(0.14)))
                    }
                    ForEach(fp.loadedProcedures, id: \.kind) { proc in
                        HStack(spacing: 4) {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .font(.dsLabelS)
                            Text(proc.displayLine).font(.dsLabelSBold).lineLimit(1)
                            Button { Haptics.impact(.light); model.clearLoadedProcedure(kind: proc.kind) } label: {
                                Image(systemName: "xmark.circle.fill").font(.dsLabelS)
                            }
                            .buttonStyle(.plainHaptic).accessibilityIdentifier("clear-loaded-\(proc.kind)")
                        }
                        .foregroundStyle(p.accent)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(p.accent.opacity(0.14)))
                    }
                } else {
                    Text("Type a route above — airports, fixes, VORs, and airways are recognized as you go.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
            .padding(.trailing, 16)
        }
        .frame(minHeight: 18)
    }

    // MARK: right column — actions

    private func rightColumn(_ p: Palette) -> some View {
        // One row now. ForeFlight used to sit above this as a filled capsule and was the largest
        // thing on the strip — see `sendButton` for why it is not any more.
        actionIcons(p).frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// The small action icons (.fpl import/share / map / collapse) — shared by both layouts.
    private func actionIcons(_ p: Palette) -> some View {
        HStack(spacing: 10) {
            // Import a plan built in ForeFlight (its share sheet exports a Garmin .fpl).
            Button { Haptics.impact(.light); showFPLImporter = true } label: {
                Image(systemName: "square.and.arrow.down").font(.dsLabel).foregroundStyle(p.accent)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("plan-import-fpl").accessibilityLabel("Import .fpl plan")
            .fileImporter(isPresented: $showFPLImporter,
                          allowedContentTypes: [.xml, .data]) { result in
                switch result {
                case .success(let url): ATCTranscribeApp.openPlan(url, in: model)   // says how it went
                case .failure(let e):
                    model.say("Couldn’t open the file. \(e.localizedDescription)",
                              icon: "exclamationmark.triangle", tone: .warn)
                }
            }
            if let fplURL {
                ShareLink(item: fplURL) {
                    Image(systemName: "square.and.arrow.up").font(.dsLabel).foregroundStyle(p.accent)
                }
                .buttonStyle(.plainHaptic).accessibilityIdentifier("plan-share-fpl")
            }
            Button { Haptics.impact(.light); model.showRouteMap = true } label: {
                Image(systemName: "map").font(.dsLabel).foregroundStyle(p.accent)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("flight-plan-map").accessibilityLabel("View route on map")
            if model.foreflightEnabled { sendButton(p) }
            // ⚠️ THE PRIMARY ACTION, AND IT IS THE ONLY FILLED CONTROL ON THE STRIP. ForeFlight used
            // to hold that position; the pilot reported it as far too big for what it does. Accepting
            // the plan is what happens on every single visit to this strip — handing it to another
            // app is occasional, and only for the pilots who fly with both.
            Button {
                Haptics.impact(.light)
                commitPendingEdits()   // the number-pad altitude has no submit — don't lose it
                withAnimation(.easeInOut(duration: 0.22)) { model.showFlightPlanBar = false }
            } label: {
                Image(systemName: "checkmark")
                    .font(.dsLabelBold)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 30)
                    .background(Capsule().fill(p.accent))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("plan-bar-done").accessibilityLabel("Done — collapse flight plan")
        }
    }

    /// One-tap hand-off of the CURRENT strip contents (pending edits are committed first).
    ///
    /// ⚠️ DEMOTED FROM A FILLED CAPSULE TO A GLYPH, deliberately. It was the biggest control on the
    /// strip, which made the second-most-common action look like the main one — reported from the
    /// air exactly that way. Sending to ForeFlight is a hand-off to another app, taken occasionally
    /// and only by pilots who fly with both; the check mark beside it is pressed every time.
    ///
    /// It keeps the paperplane and its accessibility LABEL still says ForeFlight, so nothing is
    /// harder to find — only smaller.
    private func sendButton(_ p: Palette) -> some View {
        let enabled = model.offersForeFlight && model.flightPlan != nil
        return Button {
            Haptics.impact(.medium)
            commitPendingEdits()
            model.openInForeFlight()
        } label: {
            Image(systemName: "paperplane.fill")
                .font(.dsLabel)
                .foregroundStyle(enabled ? p.accent : p.textDim)
        }
        .buttonStyle(.plainHaptic).disabled(!enabled)
        .accessibilityIdentifier("plan-send-foreflight")
        .accessibilityLabel("Send to ForeFlight")
    }

    // MARK: stats row — the ForeFlight trip overview

    /// DIST / ETE / ETA / FUEL / WIND, exactly like ForeFlight's FPL header. ETE/FUEL need the
    /// selected aircraft's cruise speed / burn (edit the aircraft to set them); WIND has no
    /// offline data source, so it reads "–" just as ForeFlight does without wind data.
    private func statsRow(_ p: Palette) -> some View {
        HStack(alignment: .top, spacing: 18) {
            stat(p, "DIST", model.tripStats?.distanceText ?? "–")
            stat(p, "ETE", model.tripStats?.eteText ?? "–")
            TimelineView(.everyMinute) { context in
                stat(p, "ETA", model.tripStats?.etaText(from: context.date) ?? "–")
            }
            stat(p, "FUEL", model.tripStats?.fuelText ?? "–")
            // How much of the route has no runway in glide at the filed altitude — the preflight half
            // of the reach model (see `RouteGlideExposure`). Tap for the gaps and a climb suggestion.
            Button { showGlideGaps = true } label: {
                stat(p, "OUT OF GLIDE", RouteGlideGapView.cellText(
                    model.routeGlideExposure, tas: model.selectedAircraft?.usableCruiseKts))
            }
            .buttonStyle(.plain)
            .disabled(model.routeGlideExposure == nil)
            .accessibilityIdentifier("plan-glide-exposure")
            .popover(isPresented: $showGlideGaps) { RouteGlideGapView().environmentObject(model) }
            // The pre-flight briefing; its value is the pilot's own turn-back number, or "–" when
            // there is none (and the briefing then says land ahead).
            Button { showBriefing = true } label: {
                stat(p, "BRIEF", model.selectedAircraft?.turnbackMinimumFtAGL.map { "TB \($0.formatted())" } ?? "–")
            }
            .buttonStyle(.plain)
            .disabled(model.flightPlan == nil)
            .accessibilityIdentifier("plan-briefing")
            .popover(isPresented: $showBriefing) {
                FlightBriefingView(onEditAircraft: { a in
                    showBriefing = false
                    // A sheet cannot present while the popover is still on screen.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { editingAircraft = a }
                })
                .environmentObject(model)
                .environmentObject(metars)
            }
            stat(p, "WIND", "–")
            Spacer(minLength: 4)
            if model.flightPlan?.isStale == true {
                Label("Update plan", systemImage: "exclamationmark.triangle.fill")
                    .font(.dsLabelSBold).foregroundStyle(p.warn)
            } else if model.flightPlan != nil, !contextReady {
                Label("AI context downloading", systemImage: "arrow.down.circle")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        .accessibilityElement(children: .contain)     // keep the cells' own identifiers (see the bar)
        .accessibilityIdentifier("plan-stats")
    }

    private func stat(_ p: Palette, _ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(p.textDim)
            Text(value).font(.caption.weight(.semibold).monospaced()).foregroundStyle(p.text)
        }
    }

    // MARK: commit plumbing (live editing — no Save button)

    /// The committed plan as the route string the field shows (dep + enroute + dest).
    private var canonicalRoute: String {
        guard let fp = model.flightPlan else { return "" }
        return ([fp.departure] + fp.route + [fp.destination]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Pull the model's state into the fields — skipped for a field the pilot is typing in.
    private func syncFromModel() {
        if !routeFocused { routeText = canonicalRoute }
        if !altitudeFocused { altitudeText = model.flightPlan?.cruiseAltitudeFt.map(String.init) ?? "" }
        if !alternateFocused { alternateText = model.flightPlan?.alternate ?? "" }
    }

    /// Called on every model plan change. If the field's current text re-parses to exactly the
    /// plan the model now holds, the change was (or is equivalent to) our own commit — leave the
    /// pilot's raw text alone. Otherwise the model moved UNDER the field (an accepted EFB
    /// clearance, a map edit): the clearance wins, even mid-typing — a stale field must never
    /// silently revert an accepted amendment on blur, so the pending commit is cancelled and the
    /// field re-seeded from the plan.
    ///
    /// A change that leaves the route alone (an altitude, a loaded approach) is not a reason to throw away what
    /// the pilot is still typing.
    private func reconcileWithModel(routeMoved: Bool) {
        let parsed = FlightPlan.parseRoute(routeText, current: model.flightPlan)
        let field = (parsed.departure ?? "", parsed.destination ?? "", parsed.route)
        let plan = (model.flightPlan?.departure ?? "", model.flightPlan?.destination ?? "",
                    model.flightPlan?.route ?? [])
        if field != plan, routeMoved || !routeFocused {
            commitTask?.cancel()
            routeText = canonicalRoute            // the model (clearance / map edit) wins
        }
        if !altitudeFocused { altitudeText = model.flightPlan?.cruiseAltitudeFt.map(String.init) ?? "" }
        if !alternateFocused { alternateText = model.flightPlan?.alternate ?? "" }
    }

    static func sameRoute(_ a: FlightPlan?, _ b: FlightPlan?) -> Bool {
        (a?.departure ?? "") == (b?.departure ?? "") && (a?.destination ?? "") == (b?.destination ?? "")
            && (a?.route ?? []) == (b?.route ?? [])
    }

    /// Debounced live commit: (re)arm on every keystroke; fires after the pilot pauses.
    private func scheduleRouteCommit(_ text: String) {
        guard routeFocused else { return }              // programmatic sync, not a pilot edit
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.commitDelayNS)
            guard !Task.isCancelled, !Self.pauseWouldDropProcedure(routeText, plan: model.flightPlan) else { return }
            commitRouteNow()
        }
    }

    /// A pause in the middle of typing is not a decision to give up a loaded procedure: with the destination half
    /// typed, committing would drop the approach for good. Return, leaving the field, Done and Send still commit it.
    static func pauseWouldDropProcedure(_ text: String, plan: FlightPlan?) -> Bool {
        guard let plan else { return false }
        let r = FlightPlan.parseRoute(text, current: plan)
        return !plan.proceduresDropped(ifDeparture: r.departure ?? "", destination: r.destination ?? "").isEmpty
    }

    /// Commit the route field now (pause / return / focus loss / Send). No-op when unchanged, so
    /// the flightPlan didSet chain (save, grounding, prefetch) doesn't churn.
    private func commitRouteNow() {
        commitTask?.cancel()
        let text = routeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != canonicalRoute else { return }
        model.commitRouteString(text)
    }

    /// Commit the altitude box (digits only; empty clears).
    private func commitAltitude() {
        let digits = altitudeText.filter(\.isNumber)
        model.setCruiseAltitude(digits.isEmpty ? nil : Int(digits))
    }

    /// Commit the alternate box (empty clears).
    private func commitAlternate() {
        model.setAlternate(alternateText)
    }

    /// Flush every pending field edit — Send and Collapse call this so what leaves the strip is
    /// exactly what's on screen.
    private func commitPendingEdits() {
        commitRouteNow()
        commitAltitude()
        commitAlternate()
    }

    /// A ForeFlight-style field box (matches InputBar.field styling).
    private func box(_ p: Palette, @ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
    }

    /// Colour per route-leg kind — the shared EntityTint table (night-safe warm ramp included).
    private func legColor(_ kind: RouteKind, _ p: Palette) -> Color {
        EntityTint.leg(kind, p, model.theme)
    }
}

// MARK: - Stratux / traffic strip

/// Live ADS-B traffic in range — from the **Stratux receiver** when its link is enabled, otherwise
/// adsb.lol. The always-on link toggle (top of the strip) streams traffic + GPS independent of
/// the input source (that only gates cockpit audio + Start). Renders `model.aircraft` verbatim
/// (freshness is the service actor's job). While the link is on it shows the LINK state:
/// idle → connecting → **connected** (green) → error. Shown/hidden by the Stratux heading icon
/// (itself tinted by link state). (Was carousel page 3.)
struct StratuxBar: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        VStack(alignment: .leading, spacing: 8) {
            // The always-on Stratux link: traffic + GPS stream whenever this is on and the app is
            // foregrounded — independent of the input source (that only gates cockpit audio + Start).
            Toggle(isOn: linkBinding) {
                Text("Stratux link").font(.dsLabelBold).foregroundStyle(p.text)
            }
            .tint(p.accent)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("stratux-enable-bar")
            Group {
                if model.stratuxEnabled {
                    stratux(p)
                } else if !model.adsbStreamingEnabled {
                    offState(p, "antenna.radiowaves.left.and.right.slash", "Online ADS-B off — enable in Settings")
                } else if model.aircraft.isEmpty {
                    offState(p, "antenna.radiowaves.left.and.right", emptyText)
                } else {
                    traffic(p, icon: "antenna.radiowaves.left.and.right", iconColor: p.accent, titleColor: p.text,
                            title: "\(model.aircraft.count) in range", trailing: model.aircraftUpdatedAt.map(updatedLabel))
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.bg)
        .barSeparator(p)
        .accessibilityIdentifier("stratux-bar")
    }

    /// Toggle binding that adds a haptic tap on change; `AppModel.stratuxEnabled`'s didSet stays the
    /// source of truth (persists + reconciles the traffic providers).
    private var linkBinding: Binding<Bool> {
        Binding(get: { model.stratuxEnabled }, set: { Haptics.impact(.light); model.stratuxEnabled = $0 })
    }

    /// The Stratux ADS-B link state.
    @ViewBuilder private func stratux(_ p: Palette) -> some View {
        switch model.stratuxStatus {
        case .idle:
            offState(p, "dot.radiowaves.up.forward", "Stratux link on — waiting for the receiver")
        case .connecting:
            HStack(spacing: 10) {
                ProgressView().controlSize(.mini).tint(p.warn)
                Text("Connecting to Stratux…").font(.dsLabelBold).foregroundStyle(p.warn)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .accessibilityIdentifier("stratux-connecting")
        case .connected:
            traffic(p, icon: "dot.radiowaves.up.forward", iconColor: p.good, titleColor: p.good,
                    title: "Stratux ADS-B connected",
                    trailing: model.stratuxGPS.flatMap { $0.hasFix ? "\($0.fixLabel) · \($0.satellites) sat" : nil },
                    emptyNote: "Connected — no traffic in range yet")
                .accessibilityIdentifier("stratux-connected")
        case .error(let msg):
            offState(p, "antenna.radiowaves.left.and.right.slash", "Stratux link: \(msg) — retrying", color: p.bad)
        }
    }

    /// Shared header + nearest-aircraft chips for a populated/connected traffic state.
    @ViewBuilder private func traffic(_ p: Palette, icon: String, iconColor: Color, titleColor: Color,
                                      title: String, trailing: String?, emptyNote: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.dsLabelS).foregroundStyle(iconColor)
                Text(title).font(.dsLabelBold).foregroundStyle(titleColor)
                Spacer(minLength: 4)
                if let trailing { Text(trailing).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(1) }
            }
            if model.aircraft.isEmpty {
                Text(emptyNote ?? "No traffic in range").font(.dsLabelS).foregroundStyle(p.textDim)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(model.aircraft.prefix(20)) { ac in
                            Text(ac.label ?? ac.hex)
                                .font(.caption2.weight(.semibold).monospaced()).foregroundStyle(p.text)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(p.surfaceAlt).clipShape(Capsule())
                        }
                    }
                    .padding(.trailing, 16)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var emptyText: String {
        if case .error = model.adsbStatus { return "ADS-B feed unavailable — retrying" }
        let icao = model.airport.isEmpty ? "KDFW" : model.airport.uppercased()
        return "Searching for traffic near \(icao)…"
    }

    /// Manual "updated …" stamp — avoids the future-tense flicker ("in 0 seconds") that the relative
    /// formatter emits on a sub-second-old snapshot.
    private func updatedLabel(_ at: Date) -> String {
        let s = max(0, Date().timeIntervalSince(at))
        return s < 2 ? "updated just now" : "updated \(Int(s))s ago"
    }

    private func offState(_ p: Palette, _ icon: String, _ text: String, color: Color? = nil) -> some View {
        let c = color ?? p.textDim
        return HStack(spacing: 10) {
            Image(systemName: icon).font(.callout).foregroundStyle(c)
            Text(text).font(.dsLabel).foregroundStyle(c).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }
}

// MARK: - Input strip

/// The input controls, extracted from the old controls bar into a collapsible strip (toggled by the
/// heading-bar input icon; the ✓ collapses it). Start/Stop moved to the heading power button and the
/// live input meter moved to the transcript header, so this strip is purely "what am I listening to
/// and how": source picker, feed monitor, and the link/airport/frequency context for the chosen
/// source. Nothing here changes the capture pipeline — same bindings as before.
struct InputBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var widgets: WidgetStore
    @Environment(\.horizontalSizeClass) private var hSize
    static let freqs = ["auto", "approach", "departure", "tower", "ground", "clearance", "center", "ctaf"]

    var body: some View {
        let p = model.palette
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text("Input").font(.dsLabel).foregroundStyle(p.textDim)
                    Picker("Input", selection: $model.source) {
                        ForEach(SourceKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).tint(p.text)
                    // Locked while a REAL capture is live: the audio source is bound into the pipeline at
                    // Start, so switching it mid-run would leave the run pulling from the old provider (a
                    // Stratux↔feed split-brain). Stop to change inputs — mirrors the model picker's gate.
                    // (Not locked in the model-less demo, which shows `.live` but binds no source.)
                    .disabled(model.isLiveCapturing)
                    .accessibilityIdentifier("source-picker")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))

                Spacer(minLength: 0)

                // Open/close the live transcript widget right from the input controls (regular width —
                // on compact the transcript is a fixed bottom card, not a floating widget).
                if hSize == .regular {
                    Button {
                        Haptics.impact(.light)
                        withAnimation(.easeInOut(duration: 0.2)) { widgets.toggle(.transcript) }
                    } label: {
                        Image(systemName: widgets.isVisible(.transcript) ? "captions.bubble.fill" : "captions.bubble")
                            .font(.system(size: 15))
                            .foregroundStyle(widgets.isVisible(.transcript) ? p.accent : p.textDim)
                            .frame(width: 30, height: 26)
                    }
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("transcript-widget-toggle")
                    .accessibilityLabel("Transcript widget")
                    .accessibilityAddTraits(widgets.isVisible(.transcript) ? [.isSelected] : [])
                }

                // Listen to the live feed / Stratux cockpit audio through the speakers (verify it's
                // arriving). Feed/Stratux only — mic/USB would feed back.
                if model.source == .liveFeed || model.source == .stratux {
                    Button {
                        Haptics.impact(.light)
                        model.monitorEnabled.toggle()
                    } label: {
                        Image(systemName: model.monitorEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(model.monitorEnabled ? p.accent : p.textDim)
                            .frame(width: 30, height: 26)
                    }
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("monitor-toggle")
                    .accessibilityLabel("Listen to feed")
                }

                // Collapse the strip to tidy the screen — mirrors the heading-bar input toggle.
                Button {
                    Haptics.impact(.light)
                    withAnimation(.easeInOut(duration: 0.22)) { model.showInputBar = false }
                } label: {
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent).frame(width: 30, height: 26)
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("input-bar-done")
                .accessibilityLabel("Collapse input")
            }

            // The link + airport/frequency context apply ONLY to the internet live feed;
            // they are hidden for the microphone and USB-audio inputs.
            if model.source.needsLink {
                field(icon: "link", placeholder: "LiveATC link or stream URL", text: $model.streamURL)
                HStack(spacing: 10) {
                    field(icon: "airplane", placeholder: "Airport context (e.g. KDFW)", text: $model.airport)
                    Picker("Frequency", selection: $model.frequency) {
                        ForEach(Self.freqs, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).tint(p.text)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                }
            }

            // Stratux: cockpit audio + on-board traffic/GPS over the receiver's Wi-Fi. The airport sets
            // the corrector's facility phraseology; the chip shows the live link/GPS/traffic state. The
            // receiver address lives in Settings › Stratux receiver.
            if model.source == .stratux {
                HStack(spacing: 10) {
                    field(icon: "airplane", placeholder: "Airport context (e.g. KBOS)", text: $model.airport)
                    StratuxStatusChip()
                }
            }

            HStack(spacing: 8) {
                Text(model.detail).font(.dsLabel).foregroundStyle(p.textDim).lineLimit(1)
                Spacer(minLength: 4)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(p.bg)
        .barSeparator(p)
        .accessibilityIdentifier("input-bar")
    }

    private func field(icon: String, placeholder: String, text: Binding<String>) -> some View {
        let p = model.palette
        return HStack(spacing: 8) {
            Image(systemName: icon).font(.dsLabel).foregroundStyle(p.textDim)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain).autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Standby

/// Floating low-power banner shown over a dimmed (but still visible) console while in standby.
/// Capture is stopped and the audio session released (see `AppModel.enterStandby`) so an unattended
/// quiet feed stops draining the battery; the transcript stays on screen. Resume restarts whatever
/// was running.
struct StandbyBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let p = model.palette
        VStack {
            Spacer()
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "power").foregroundStyle(p.accent)
                    Text("Standby — capture paused").font(.dsHeadline)
                        .foregroundStyle(p.text)
                }
                Button { model.exitStandby() } label: {
                    Text(model.resumeSourceLabel.map { "Resume \($0)" } ?? "Resume")
                        .font(.dsHeadline)
                        .padding(.horizontal, 28).padding(.vertical, 12)
                        .background(p.accent).foregroundStyle(p.bg)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("standby-resume")
            }
            .padding(20)
            .background(p.surface)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }
}

// MARK: - Input level meter

/// A compact live audio-level meter shown next to Start/Stop while a source is running.
/// Source-agnostic (mic, USB, internet feed, replay) — proof that audio is actually flowing.
struct InputLevelMeter: View {
    @EnvironmentObject var model: AppModel
    private let bars = 7

    var body: some View {
        let p = model.palette
        let level = model.inputLevel
        let active = level > 0.02
        return HStack(spacing: 4) {
            Image(systemName: model.source == .liveFeed ? "dot.radiowaves.left.and.right" : "mic.fill")
                .font(.dsLabelS)
                .foregroundStyle(active ? p.accent : p.textDim)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<bars, id: \.self) { i in
                    let threshold = Float(i + 1) / Float(bars)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(level >= threshold ? p.accent : p.border)
                        .frame(width: 3, height: 5 + CGFloat(i) * 1.6)
                }
            }
            .frame(height: 18, alignment: .bottom)
            .animation(.easeOut(duration: 0.12), value: level)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(p.surfaceAlt).clipShape(Capsule())
        .overlay(Capsule().stroke(p.border, lineWidth: 1))
        .accessibilityLabel("Input level")
    }
}

// MARK: - Transcribing indicator

/// A small "Transcribing… Ns" pill shown while a transmission is being decoded. The elapsed time makes
/// a slow model legible: if it climbs to many seconds per transmission, the model is the bottleneck
/// (not a stalled pipeline). Disappears between transmissions.
struct TranscribingIndicator: View {
    @EnvironmentObject var model: AppModel
    @State private var now = Date()
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        let p = model.palette
        let secs = model.transcribeStartedAt.map { max(0, now.timeIntervalSince($0)) }
        return HStack(spacing: 5) {
            ProgressView().controlSize(.mini).tint(p.accent)
            Text(secs.map { $0 >= 1 ? String(format: "Transcribing… %.0fs", $0) : "Transcribing…" } ?? "Transcribing…")
                .font(.caption2.monospaced()).foregroundStyle(p.textDim)
        }
        .onReceive(tick) { now = $0 }
        .accessibilityIdentifier("transcribing-indicator")
    }
}

// MARK: - Squelch controls

/// Reusable squelch editor — used in Settings AND in the popover from the input meter. The
/// threshold slider is ALWAYS visible (disabled while Auto is on) so there's a clear way to set the
/// minimum energy that wakes the transcriber, with a live input-level reference while running.
struct SquelchControls: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.palette
        return VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $model.squelchAuto) {
                Text("Auto squelch").font(.dsLabel).foregroundStyle(p.text)
            }
            Text("Auto learns the channel's noise floor from the gaps between transmissions and only wakes the transcriber on real speech. Turn it off to set the minimum energy yourself.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.1").font(.dsLabelS).foregroundStyle(p.textDim)
                Slider(value: $model.manualSquelch, in: 0...1)
                Image(systemName: "speaker.wave.3").font(.dsLabelS).foregroundStyle(p.textDim)
            }
            .disabled(model.squelchAuto)
            .opacity(model.squelchAuto ? 0.4 : 1)
            .accessibilityIdentifier("squelch-slider")
            Text(model.squelchAuto
                 ? "Threshold is automatic — turn off Auto to set it manually."
                 : "Higher = needs a louder signal to start transcribing (fewer false wakes); lower = more sensitive.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
            Button { model.showMicCalibration = true } label: {
                Label("Calibrate microphone…", systemImage: "mic.badge.plus")
                    .font(.dsLabelBold).foregroundStyle(p.accent)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("calibrate-mic-button")
            if !model.squelchAuto, model.calibratedGateRMS != nil {
                Label("Calibrated to your mic — move the slider to override.", systemImage: "checkmark.seal.fill")
                    .font(.dsLabelS).foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Records your background noise, then your voice, and sets the threshold between them — best when Auto isn't gating a noisy room.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isRunning {
                HStack(spacing: 8) {
                    Text("Live input").font(.dsLabelS).foregroundStyle(p.textDim)
                    InputLevelMeter()
                }
                .padding(.top, 2)
            }
        }
    }
}

// MARK: - Floating widget canvas (regular width)

/// Lays out every visible floating widget over the map. Each card is a `FloatingWidgetContainer`
/// positioned from its persisted `WidgetFrame`; the canvas itself is transparent, so taps between cards
/// fall through to the map behind it.
struct FloatingCanvas: View {
    /// Observe ONLY the widget store (layout + probe) — never `AppModel` — so the several-per-second
    /// live-data storm doesn't re-run this body (and rebuild every card) while one is being dragged. The
    /// palette is passed in as a value so a theme switch still restyles the cards, and each card's live
    /// content (transcript, etc.) keeps its own `AppModel` subscription from the environment.
    @EnvironmentObject var widgets: WidgetStore
    let palette: Palette

    private var frames: [WidgetFrame] {
        widgets.layout.items.filter {
            // `hiddenFromUI` first: it must win over a saved `visible: true` from build 109, and over
            // anything a mutator sets, so a transcription card can never reach the canvas in this build.
            guard !$0.kind.hiddenFromUI else { return false }
            guard $0.kind != widgets.leftPane, $0.kind != widgets.rightPane else { return false }   // docked in a side pane
            return $0.kind == .objectInfo ? (widgets.mapProbe != nil) : $0.visible
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(frames) { frame in
                    FloatingWidgetContainer(frame: frame, container: geo.size, palette: palette, widgets: widgets) {
                        widget(frame.kind)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Stable reference frame for the card drag/resize gestures (Issue 3). Measuring the drag
            // in the card's OWN (.local) space fed back into `.position`, which moves that same space —
            // an oscillation most visible when the finger is nearly still. This canvas space doesn't
            // move, so the translation is the pure finger delta and the card tracks 1:1.
            .coordinateSpace(.named(Self.dragSpace))
            // Docked side panes (a widget dragged to the edge) ride ABOVE the floating cards, flush to
            // the screen edge, full height.
            .overlay(alignment: .leading) {
                if let kind = widgets.leftPane {
                    SidePane(side: .left, kind: kind, container: geo.size, palette: palette, widgets: widgets) { widget(kind) }
                }
            }
            .overlay(alignment: .trailing) {
                if let kind = widgets.rightPane {
                    SidePane(side: .right, kind: kind, container: geo.size, palette: palette, widgets: widgets) { widget(kind) }
                }
            }
            .animation(.easeInOut(duration: 0.22), value: widgets.leftPane)
            .animation(.easeInOut(duration: 0.22), value: widgets.rightPane)
        }
    }

    static let dragSpace = "floatingCanvas"

    @ViewBuilder private func widget(_ kind: FloatingWidgetKind) -> some View {
        switch kind {
        case .transcript:  TranscriptCard()
        case .flightPlan:  EmptyView()   // retired — the flight plan is the strip under the top bar now
        case .objectInfo:  if let probe = widgets.mapProbe {
            // .id(probe.id): a NEW map tap must reset the card's internal state (picked object, open
            // tab) — the card stays mounted in its container (floating or docked pane), so without an
            // identity change the previous object stays frozen on screen.
            MapObjectView(result: probe, onClose: { widgets.mapProbe = nil }).id(probe.id)
        }
        case .proofOfLife: SidebarWidget.proofOfLife.card
        case .stratux:     SidebarWidget.stratux.card
        case .host:        SidebarWidget.host.card
        case .latency:     SidebarWidget.latency.card
        case .diagnostics: SidebarWidget.diagnostics.card
        case .gps:         GPSReadoutCard()
        case .nrst:        NRSTPanelView()
        case .landable:    LandableGroundPanelView(controller: LZRiskController.shared)
        }
    }
}

/// Top-bar menu to show/hide the floating widgets and reset the layout (replaces the old bar toggles).
struct WidgetsMenu: View {
    @EnvironmentObject var widgets: WidgetStore
    @EnvironmentObject var model: AppModel
    var iconSize: CGFloat = 19
    var body: some View {
        Menu {
            ForEach(widgets.layout.items.filter { $0.kind.userManageable }) { f in
                Button {
                    Haptics.impact(.light)
                    if f.visible { widgets.update(f.kind) { $0.visible = false } } else { widgets.show(f.kind) }
                } label: { Label(f.kind.title, systemImage: f.visible ? "checkmark" : f.kind.symbol) }
            }
            Divider()
            Button { Haptics.impact(.light); model.showGPSBar.toggle() } label: {
                Label("GPS bar (bottom)", systemImage: model.showGPSBar ? "checkmark" : "ruler")
            }
            Divider()
            Button { Haptics.impact(.light); widgets.reset() } label: {
                Label("Reset layout", systemImage: "arrow.counterclockwise")
            }
        } label: {
            Image(systemName: "rectangle.3.group").font(.system(size: iconSize)).frame(width: 30, height: 30)
        }
        .accessibilityIdentifier("widgets-menu").accessibilityLabel("Widgets")
    }
}

// MARK: - Reusable card

struct Card<Content: View>: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.floatingSurface) private var floating   // hosted in a FloatingWidgetContainer?
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        let p = model.palette
        VStack(alignment: .leading, spacing: 10) {
            // Literal .uppercased() (not just textCase): the rendered string IS the accessibility
            // string, and UI tests + AX match the uppercase title (staticTexts["HOST"]).
            Text(title.uppercased())
                .dsSectionHeader(p)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        // When floating, the container owns the (opacity-adjustable) background — drop our own chrome.
        .background(floating ? Color.clear : p.surface)
        .clipShape(RoundedRectangle(cornerRadius: floating ? 0 : DS.Radius.r4))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.border, lineWidth: floating ? 0 : DS.Stroke.control))
    }
}

#Preview {
    ConsoleView()
        .environmentObject(AppModel())
        .environmentObject(ModelDownloadManager())
}
