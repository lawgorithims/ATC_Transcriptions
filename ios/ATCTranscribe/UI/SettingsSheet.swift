import SwiftUI

/// Settings sheet — organized into category sub-pages (Transcription & AI, Audio & speakers, Traffic &
/// connections, Charts & downloads, General) so the many controls aren't one long wall. Each category is
/// a NavigationLink that pushes a page of the relevant `Card`s; the Done button is reachable from every
/// page. Model picking, correction tuning, downloads, connections, and the buried test-bench unlock all
/// live under their category.
struct SettingsSheet: View {
    @State private var probingCockpit = false
    @EnvironmentObject var model: AppModel
    @ObservedObject private var updates = AppUpdateChecker.shared
    @EnvironmentObject var downloads: ModelDownloadManager
    @EnvironmentObject var account: AccountStore
    @Environment(\.dismiss) private var dismiss

    /// Taps on the version row — 7 unlocks the buried test bench. Transient (not persisted); the
    /// unlock itself persists via `model.diagnosticsEnabled`.
    @State private var versionTaps = 0

    var body: some View {
        let p = model.palette
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let offer = updates.offer {
                        AppUpdateCard(offer: offer, palette: p).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.surface).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
                    }
                    // Both of these pages are wholly transcription — speech models, correction tuning,
                    // squelch, mic calibration, speaker separation. Gated as whole DOORS rather than by
                    // restructuring the list, because "Charts & downloads" below is one of only three
                    // routes to the EFB download UI and must not be disturbed.
                    if Features.transcription {
                        categoryLink("Transcription & AI", "waveform", "Speech models · active model · correction",
                                     id: "settings-cat-transcription") {
                            categoryPage("Transcription & AI") { transcriptionCategory }
                        }
                        categoryLink("Audio & speakers", "mic", "Squelch · calibrate mic · speaker separation",
                                     id: "settings-cat-audio") {
                            categoryPage("Audio & speakers") { audioCategory }
                        }
                    }
                    // Asked for directly: "need a way to edit the plane details in the settings".
                    // First of the non-transcription rows because on an EFB the airplane is the
                    // subject — and because with transcription gated off it becomes the first row.
                    categoryLink("Aircraft", "airplane", aircraftSubtitle, id: "settings-cat-aircraft") {
                        AircraftHangarView().environmentObject(model)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                            }
                    }
                    categoryLink("Account", account.isSignedIn ? "person.crop.circle.fill" : "person.crop.circle",
                                 accountSubtitle, id: "settings-cat-account") {
                        AccountScreen()
                    }
                    categoryLink("Traffic & connections", "dot.radiowaves.up.forward", "ADS-B · Stratux · ForeFlight",
                                 id: "settings-cat-connections") {
                        categoryPage("Traffic & connections") { connectionsCategory }
                    }
                    categoryLink("Charts & downloads", "map", "Offline VFR/IFR charts & approach plates",
                                 id: "settings-cat-downloads") {
                        DownloadsView(bag: model.plateBag).environmentObject(model)
                    }
                    categoryLink("Data activity", "wifi.exclamationmark",
                                 "What the app is downloading \u{00B7} pause \u{00B7} prioritise",
                                 id: "settings-cat-netactivity") {
                        NetworkActivityView().environmentObject(model)
                    }
                    categoryLink("Satellites", "antenna.radiowaves.left.and.right",
                                 "Predicted GPS geometry · interference check",
                                 id: "settings-cat-satellites") {
                        SatellitesView().environmentObject(model)
                    }
                    categoryLink("General", "gearshape", "Display · GPS alerts · what’s new",
                                 id: "settings-cat-general") {
                        categoryPage("General") { generalCategory }
                    }
                    // Hidden Developer section — unlocked by the same 7-tap version gesture as the test bench.
                    if model.diagnosticsEnabled {
                        categoryLink("Developer · Globe", "globe.americas.fill", "Experimental globe engine · battery A/B",
                                     id: "settings-cat-developer") {
                            categoryPage("Developer · Globe") { developerCategory }
                        }
                    }
                }
                .padding(16)
            }
            .background(p.bg)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
    }

    /// Says how many airplanes are on file, and names the filed one — a subtitle reading "3
    /// aircraft" tells the pilot the list is worth opening, which "Performance · glide · turn-back"
    /// does not.
    private var aircraftSubtitle: String {
        let n = model.aircraftProfiles.count
        guard n > 0 else { return "Add the airplane you fly · performance · glide" }
        let filed = model.selectedAircraft?.callsign
        let plural = n == 1 ? "1 aircraft" : "\(n) aircraft"
        return filed.map { "\(plural) · \($0) filed" } ?? plural
    }

    /// Signed out, say what an account is *for* rather than just "Sign in" — the honest answer is
    /// that it carries a subscription between devices, and nothing else.
    private var accountSubtitle: String {
        if let email = account.user?.email { return email }
        return "Sign in or create an account · optional"
    }

    // MARK: Category navigation

    /// A top-level category row that pushes `destination`. Mirrors the existing Downloads/What's-new
    /// NavigationLink idiom (icon + title + subtitle + chevron).
    private func categoryLink<D: View>(_ title: String, _ icon: String, _ subtitle: String, id: String,
                                       @ViewBuilder destination: @escaping () -> D) -> some View {
        let p = model.palette
        return NavigationLink { destination() } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.body).foregroundStyle(p.accent).frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.dsHeadline).foregroundStyle(p.text)
                    Text(subtitle).font(.dsLabelS).foregroundStyle(p.textDim)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.dsLabel).foregroundStyle(p.textDim)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.surface)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
    }

    /// A pushed category page: a scroll of its Cards with the title + a Done button (so Done is reachable
    /// without popping back to the category list first).
    @ViewBuilder
    private func categoryPage<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        ScrollView {
            VStack(spacing: 16) { content() }.padding(16)
        }
        .background(model.palette.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }

    /// DEVELOPER-ONLY globe test harness (hidden behind the 7-tap unlock). Flip the Map tab between flat
    /// Mercator and the experimental globe engine, and open the live battery readout for the on-device A/B —
    /// the vehicle for validating the MapLibre-globe fork (see ios/docs/GLOBE_FORK_PLAN.md).
    @ViewBuilder private var developerCategory: some View {
        let p = model.palette
        #if canImport(MapLibre)
        Card(title: "Map projection") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.useGlobeProjection) {
                    Text("Globe projection (experimental)").font(.dsLabel).foregroundStyle(p.text)
                }
                .tint(p.accent)
                .accessibilityIdentifier("globe-projection-toggle")
                Text(model.useMapLibreMap
                     ? "Curves the chart onto a sphere (custom globe fork). Turn on, then on the Map PINCH-ZOOM OUT until the chart curves into a full globe — drag to rotate it, pinch back in and it flattens seamlessly to the flat chart. Curvature shows below ~z6; at normal chart zooms it's imperceptible by design. Flipping remounts the map."
                     : "Requires the New GPU map (MapLibre) engine — turn it on in General → Map engine first.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        #else
        Card(title: "Map projection") {
            Text("MapLibre is not linked in this build.").font(.dsLabelS).foregroundStyle(p.textDim)
        }
        #endif
        Card(title: "Battery A/B") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Compare globe vs flat idle cost with transcription OFF. mapFPS ≈ 0 at idle is the goal.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                NavigationLink { BatteryDiagnosticsView().environmentObject(model) } label: {
                    HStack {
                        Text("Live battery diagnostics").font(.callout).foregroundStyle(p.text)
                        Spacer()
                        Image(systemName: "chevron.right").font(.dsLabel).foregroundStyle(p.textDim)
                    }
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("dev-battery-diagnostics")
            }
        }
    }

    // MARK: Categories

    @ViewBuilder private var transcriptionCategory: some View {
        let p = model.palette
        // Opt-in on-device transcript log. Lives in this category (not the old flat settings list) since
        // the settings sheet was reorganized into categories upstream — it is a transcription setting.
        Card(title: "Transcript log") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.transcriptLoggingEnabled) {
                    Text("Save transcript log").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("transcript-log-toggle")
                Text("Saves every transmission — raw text, corrections, the parsed instruction, its confidence, and the GPS integrity at the time — to a private file on this device for QA and to improve the model. Off by default. Stays on this device; never uploaded.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                if let url = model.transcriptLogFileURL {
                    ShareLink(item: url) {
                        Label("Export transcript log", systemImage: "square.and.arrow.up")
                            .font(.dsLabelBold).foregroundStyle(p.accent)
                    }
                    .accessibilityIdentifier("transcript-log-export")
                }
            }
            .task(id: model.transcriptLoggingEnabled) { await model.flushTranscriptLog() }
        }
        Card(title: "Models") {
            VStack(spacing: 10) {
                ForEach(ModelCatalog.all) { entry in
                    ModelDownloadRow(entry: entry)
                }
                Text("Models download once over Wi-Fi and are stored on this device. The required speech model is needed to transcribe; the others are optional (higher-accuracy model, a stock model for accuracy comparison, on-device AI fixer).")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Card(title: "Transcription model") {
            VStack(spacing: 10) {
                KV("Active model", model.activeModelLabel)
                if let s = model.measuredSpeed {
                    KV("Measured speed", String(format: "%.1f× real-time", s))
                }
                VStack(spacing: 8) {
                    ForEach(ModelCatalog.whisperEntries) { e in
                        modelButton(e.id, e.shortLabel)
                    }
                }
            }
        }
        Card(title: "Transcript correction") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $model.correctionEnabled) {
                    Text("Vocabulary correction").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("correction-toggle")
                Text("Normalizes spoken numbers, collapses repetition loops, and snaps near-miss callsign / runway / waypoint names onto the airport vocabulary. On-device, instant, zero dependencies.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                Rectangle().fill(p.border).frame(height: 1)
                Text("AI context fixer").font(.dsLabel).foregroundStyle(p.text)
                HStack(spacing: 8) {
                    backendButton(.off, "Off")
                    backendButton(.local, "On-device")
                    backendButton(.foundation, "Apple Intel.")
                }
                .disabled(!model.correctionEnabled)
                .opacity(model.correctionEnabled ? 1 : 0.5)
                Text("A language model corrects semantic mishears, ICAO phraseology, repetition, and stray non-English words the dictionary can't — using retrieved ATC context (callsigns, phraseology, this facility's names). On-device runs on the CPU in the background so it never slows transcription; Apple Intelligence needs a capable device. Either falls back to vocabulary-only when unavailable. The raw transcript is always kept and every edit is shown.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .opacity(model.correctionEnabled ? 1 : 0.5)

                Rectangle().fill(p.border).frame(height: 1)
                Toggle(isOn: $model.skipWhenConfident) {
                    Text("Skip the AI fixer when confident").font(.dsLabel).foregroundStyle(p.text)
                }
                .disabled(!model.correctionEnabled || model.llmBackend == .off)
                HStack(spacing: 8) {
                    sensitivityButton(.conservative, "Conservative")
                    sensitivityButton(.balanced, "Balanced")
                    sensitivityButton(.aggressive, "Aggressive")
                }
                .disabled(!model.correctionEnabled || model.llmBackend == .off || !model.skipWhenConfident)
                .opacity((model.correctionEnabled && model.llmBackend != .off && model.skipWhenConfident) ? 1 : 0.5)
                Text("Runs the AI fixer only on transmissions that look suspicious (low speech-model confidence, a callsign/runway near-miss, non-English, or repetition) and skips clearly-clean ones — saving CPU and battery. Conservative runs it more often (safest); Aggressive skips more. Skipped transmissions still show the raw + vocabulary-corrected text.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .opacity(model.correctionEnabled ? 1 : 0.5)

                Rectangle().fill(p.border).frame(height: 1)
                Text("Cloud fixer (advanced)").font(.dsLabel).foregroundStyle(p.text)
                TextField("https://your-server/fix", text: $model.remoteFixerURL)
                    .font(.dsLabelS).foregroundStyle(p.text)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .disabled(!model.correctionEnabled || model.llmBackend == .off)
                if !model.remoteFixerURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    Label(model.remoteFixerURLValid ? "Cloud second-pass enabled"
                                                    : "Needs https, or http on a private LAN host — ignored",
                          systemImage: model.remoteFixerURLValid ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.dsLabelS)
                        .foregroundStyle(model.remoteFixerURLValid ? p.accent : p.textDim)
                }
                Text("Optional. When set, the on-device fixer runs first, then a larger model at this URL gets a second pass within the same 2–3 second budget (abandoned if slow). It sees the same grounded ATC context and passes the identical safety guardrails — it can never change a number, runway, or direction the on-device model preserved. Leave blank to stay fully on-device.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                    .opacity(model.correctionEnabled ? 1 : 0.5)
            }
        }
    }

    @ViewBuilder private var audioCategory: some View {
        let p = model.palette
        Card(title: "Squelch") {
            SquelchControls()
        }
        Card(title: "Speakers") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.diarizationEnabled) {
                    Text("Separate speakers").font(.dsLabel).foregroundStyle(p.text)
                }
                Text("Splits a transmission at push-to-talk / squelch breaks and tags each speaker (S1, S2…) on its own line — so ATC and the aircraft don't share a line. Heuristic and on-device; it can't separate people talking over each other simultaneously.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                Divider().padding(.vertical, 2)
                Toggle(isOn: $model.acousticFillEnabled) {
                    Text("Guess speaker by voice (experimental)").font(.dsLabel).foregroundStyle(p.text)
                }
                .disabled(!model.diarizationEnabled)
                .accessibilityIdentifier("acoustic-fill-toggle")
                Text("When the words alone don't reveal who's talking, Obelisk can guess from the sound of the voice. On a single radio frequency every voice shares the same channel, so this is unreliable and may mislabel lines — it's off by default. Needs \"Separate speakers\" on. Lines it guesses are shown dimmed as voice-inferred.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        Card(title: "Dead air") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.deadAirFilterEnabled) {
                    Text("Ignore radio noise").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("dead-air-toggle")
                Text("Between transmissions the frequency is just static, and a speech model handed static will sometimes write a transmission that was never said — occasionally a complete-sounding clearance. Obelisk checks whether a burst actually has the rise and fall of speech before transcribing it, so noise is skipped instead of invented. It errs toward transcribing: on our test recordings it skipped no real transmission. Turn it off if you suspect a quiet call was missed.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
    }

    @ViewBuilder private var connectionsCategory: some View {
        let p = model.palette
        Card(title: "Live traffic") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.adsbStreamingEnabled) {
                    Text("Online ADS-B streaming").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("adsb-toggle")
                Text("Streams nearby aircraft (within ~30 NM of your position) from a public ADS-B feed and draws them on the map — Runs whenever it's on and the app is open; needs a network connection; off by default. If a Stratux receiver is connected, its on-board traffic is used instead. You can also toggle this from the map's Layers menu. Live data only — stale contacts are dropped.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                Text(ADSBService.attribution)
                    .font(.dsLabelS).foregroundStyle(p.textDim.opacity(0.8))
                Divider().padding(.vertical, 2)
                Toggle(isOn: $model.trafficAltitudeTagsEnabled) {
                    Text("Show traffic altitude relative to you").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("traffic-altitude-toggle")
                Text("Puts a small number beside each aircraft on the map, in hundreds of feet: +5 is 500 ft above you, -70 is 7,000 ft below you, 0 is your altitude. Works with online and Stratux traffic. An aircraft has no number when it is on the ground, when it sends no altitude that can be compared with yours, when that altitude is more than 15 seconds old, or when your own GPS altitude is missing or poor. For awareness only: it does not show every aircraft and it is not a collision warning.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        Card(title: "Stratux receiver") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.stratuxEnabled) {
                    Text("Stratux link").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("stratux-enable")
                // This page is EFB and stays; only the copy changes, because the second half of the
                // original string tells the reader to pick an input source that this build does not offer.
                Text(Features.transcription
                     ? "Connect to a Stratux ADS-B/GPS receiver over its Wi-Fi for cockpit audio plus on-board traffic and GPS — no internet needed in flight. Turn the Stratux link on (here or in the Stratux bar on the console) to stream traffic + GPS; pick “Stratux receiver” as the input source to transcribe its audio."
                     : "Connect to a Stratux ADS-B/GPS receiver over its Wi-Fi for on-board traffic and GPS — no internet needed in flight. Turn the Stratux link on (here or in the Stratux bar on the console) to stream traffic + GPS.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                HStack(spacing: 10) {
                    Text("Address").font(.dsLabel).foregroundStyle(p.textDim)
                        .frame(width: 84, alignment: .leading)
                    TextField("192.168.10.1", text: $model.stratuxHost)
                        .textFieldStyle(.plain).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).keyboardType(.numbersAndPunctuation)
                        .font(.dsLabel)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                        .accessibilityIdentifier("stratux-host")
                }
                // The ADDRESS above is EFB — traffic and GPS use it. The AUDIO PORT is not: it
                // configures the cockpit-audio sidecar, which an EFB-only build cannot consume. It was
                // left visible by the first gating pass, so the beta offered a port field for a feature
                // it does not have, next to a paragraph explaining how to stream audio to it.
                if Features.transcription {
                    HStack(spacing: 10) {
                        Text("Audio port").font(.dsLabel).foregroundStyle(p.textDim)
                            .frame(width: 84, alignment: .leading)
                        TextField("8090", value: $model.stratuxAudioPort, format: .number.grouping(.never))
                            .textFieldStyle(.plain).keyboardType(.numberPad).font(.dsLabel)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                            .frame(maxWidth: 120)
                        Spacer(minLength: 0)
                    }
                }
                Text(Features.transcription
                     ? "Traffic + GPS use the receiver's web API on \(model.stratuxHost); cockpit audio streams from the sidecar on port \(String(model.stratuxAudioPort)) at /audio.raw. Set the sidecar up with the guide in Tools/stratux. iOS will ask once for permission to find devices on your local network."
                     : "Traffic + GPS use the receiver's web API on \(model.stratuxHost). iOS will ask once for permission to find devices on your local network.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                Text(StratuxService.attribution).font(.dsLabelS).foregroundStyle(p.textDim.opacity(0.8))
            }
        }
        // ⚠️ TRANSCRIPTION-ONLY, AND GATED. The Obelisk is a cockpit-AUDIO appliance; an EFB-only
        // build has nothing to do with one. Ungated this would put the hidden half of the product
        // back into the beta's Settings, which is the thing the gate exists to prevent.
        //
        // It also closes the dangling error path the Obelisk source shipped with: selecting Obelisk
        // as an input told the pilot to "Set a valid Obelisk address in Settings › Obelisk", and no
        // such section existed.
        if Features.transcription {
            Card(title: "Obelisk") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Audio-only cockpit appliance on its own Wi-Fi — the same `/audio.raw` "
                         + "sidecar the Stratux serves, without ADS-B or GPS. Pick “Obelisk” as the "
                         + "input source to transcribe it. A cockpit can carry both; they keep "
                         + "separate addresses so selecting one never breaks the other.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                    HStack(spacing: 10) {
                        Text("Address").font(.dsLabel).foregroundStyle(p.textDim)
                            .frame(width: 84, alignment: .leading)
                        TextField(CockpitDeviceKind.obelisk.defaultHost, text: $model.obeliskHost)
                            .textFieldStyle(.plain).autocorrectionDisabled()
                            .textInputAutocapitalization(.never).keyboardType(.numbersAndPunctuation)
                            .font(.dsLabel)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                            .accessibilityIdentifier("obelisk-host")
                    }
                    HStack(spacing: 10) {
                        Text("Audio port").font(.dsLabel).foregroundStyle(p.textDim)
                            .frame(width: 84, alignment: .leading)
                        TextField("8090", value: $model.obeliskAudioPort, format: .number.grouping(.never))
                            .textFieldStyle(.plain).keyboardType(.numberPad).font(.dsLabel)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(p.surfaceAlt).clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
                            .frame(maxWidth: 120)
                            .accessibilityIdentifier("obelisk-audio-port")
                        Spacer(minLength: 0)
                    }
                    obeliskStatusRow(p)
                }
            }
        }
        Card(title: "ForeFlight") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.foreflightEnabled) {
                    Text("ForeFlight hand-off").font(.dsLabel).foregroundStyle(p.text)
                }
                .accessibilityIdentifier("foreflight-toggle")
                // The hand-off itself is EFB and stays; only the "clearance suggestions" button it
                // mentions is transcription-side.
                Text(Features.transcription
                     ? "Offer to load amended flight plans into ForeFlight — an “Accept ➔ ForeFlight” button on clearance suggestions and a send button in the flight bag. App-to-app on this device, so it works offline (no cell or internet needed). Loaded departures and arrivals are sent as their individual fixes; approaches are not sent (load those in ForeFlight itself). Review the route in ForeFlight before using it."
                     : "Send flight plans to ForeFlight from the flight bag. App-to-app on this device, so it works offline (no cell or internet needed). Loaded departures and arrivals are sent as their individual fixes; approaches are not sent (load those in ForeFlight itself). Review the route in ForeFlight before using it.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                if !model.foreflightInstalled {
                    Text("ForeFlight isn't installed on this device — the buttons stay hidden until it is.")
                        .font(.dsLabelS).foregroundStyle(p.textDim.opacity(0.8))
                }
            }
        }
    }

    @ViewBuilder private var generalCategory: some View {
        let p = model.palette
        // Second home for the theme switcher (the heading-bar ThemeMenu stays — night must be
        // reachable without opening Settings mid-flight).
        Card(title: "Appearance") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(AppTheme.allCases) { t in
                        Button { Haptics.impact(.light); model.theme = t } label: {
                            VStack(spacing: 4) {
                                Image(systemName: t.symbol).font(.system(size: 16))
                                Text(t.label).dsCapsLabel()
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                            .foregroundStyle(model.theme == t ? p.accent : p.textDim)
                            .background(model.theme == t ? p.accentMuted : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                                .stroke(model.theme == t ? p.accent : p.border, lineWidth: DS.Stroke.control))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plainHaptic)
                        .accessibilityIdentifier("settings-theme-\(t.rawValue)")
                        .accessibilityAddTraits(model.theme == t ? [.isButton, .isSelected] : .isButton)
                    }
                }
                Text("Cockpit for normal flying, Day for bright sun, Night preserves dark adaptation (red light only).")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        // The WHOLE card, not just its copy: in an EFB build `showDebug` has no consumer left. Its
        // only readers are TranscriptView (gone with the transcript) and a dev print; the Latency
        // widget it mentions is `isTranscription` and is filtered out of the Widgets menu. A switch
        // that cannot change anything, under a paragraph describing per-transmission timings that do
        // not exist, is worse than an absent one — it invites a bug report.
        if Features.transcription {
            Card(title: "Display") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $model.showDebug) {
                        Text("Show performance data").font(.dsLabel).foregroundStyle(p.text)
                    }
                    .accessibilityIdentifier("show-debug-toggle")
                    Text("Shows the per-transmission speed and latency (RTF) next to each line, color-coded green / amber / red as the device keeps up or falls behind. Off by default. The Latency widget can also be added to the sidebar by long-pressing it.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
        }
        Card(title: "GPS alerts") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(get: { model.gpsAlertsOn }, set: { model.gpsAlertsEnabled = $0 })) {
                    Text("GPS alerts").font(.dsLabel).foregroundStyle(p.text)
                }
                .tint(p.accent)
                .accessibilityIdentifier("gps-alerts-toggle")
                Text(model.gpsAlertsEnabled && model.gpsAlertsSilenced
                     ? "Silenced for this flight. Turn on to hear about lost GPS again."
                     : "A banner when GPS is lost for minutes in flight, or the position looks wrong. Off or on, the app keeps using GPS and the GPS bar shows how good it is.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        #if canImport(MapLibre)
        Card(title: "Map engine") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.useMapLibreMap) {
                    Text("New GPU map (MapLibre)").font(.dsLabel).foregroundStyle(p.text)
                }
                .tint(model.palette.accent)
                .accessibilityIdentifier("maplibre-engine-toggle")
                Text("On (default): the new MapLibre GPU/globe chart engine. Off: the classic map — a fallback that also carries a few features not yet on the new engine (procedure preview line, hazard/smoke overlays, the full-screen Route map). Both render your offline FAA charts + route + airspace + traffic + plates.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        #endif
        Card(title: "Map selection") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(WidgetStore.ProbePresentation.allCases) { mode in
                        probePresentationButton(mode)
                    }
                }
                Text("Where a tapped map object opens. The floating card can still be dragged to a screen edge to dock it, and a docked panel can be popped back out — this only sets where the next selection starts. On a narrow window the selection always opens as a bottom sheet.")
                    .font(.caption2).foregroundStyle(p.textDim)
            }
        }
        Card(title: "Battery") {
            NavigationLink {
                BatteryDiagnosticsView().environmentObject(model)
            } label: {
                HStack {
                    Label("Battery diagnostics", systemImage: "battery.100.bolt")
                        .font(.dsLabel).foregroundStyle(p.text)
                    Spacer()
                    Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
            .accessibilityIdentifier("settings-battery-diag")
        }
        Card(title: "About") {
            VStack(alignment: .leading, spacing: 10) {
                KV("Version", "\(WhatsNew.currentVersion()) (build \(WhatsNew.currentBuild()))")
                    .contentShape(Rectangle())
                    .onTapGesture { revealTestBenchAfterSevenTaps() }
                    .accessibilityIdentifier("settings-version")
                // Data sources, open-source notices and the NASA non-endorsement statement.
                // Visible to everyone — unlike everything below it, this is not behind the unlock.
                NavigationLink {
                    AcknowledgementsView().environmentObject(model)
                } label: {
                    HStack {
                        Label("Acknowledgements", systemImage: "doc.text")
                            .font(.dsLabel).foregroundStyle(p.text)
                        Spacer()
                        Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                }
                .accessibilityIdentifier("settings-acknowledgements")
                // Buried developer test bench — revealed only after 7 deliberate taps on the
                // version, because it edits flight data. Hidden again is impossible by design
                // (persisted), but it never surfaces to a user who hasn't gone looking.
                if model.diagnosticsEnabled {
                    // The bench itself is a transcription tool, but the 7-tap gesture above is NOT gated:
                    // it is also the only unlock for the flight simulator, demo flight, glide bench and
                    // the Developer - Globe page, all of which are EFB.
                    if Features.transcription {
                        NavigationLink {
                            ClearanceTestBenchView().environmentObject(model)
                        } label: {
                            HStack {
                                Label("Clearance test bench", systemImage: "airplane.circle")
                                    .font(.dsLabel).foregroundStyle(p.text)
                                Spacer()
                                Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                            }
                        }
                        .accessibilityIdentifier("settings-test-bench")
                    }
                    // Flies a simulated aircraft down the active approach so the vertical guidance can
                    // be watched working. Publishes a FAKE position — see the refusals it arms behind.
                    NavigationLink {
                        FlightSimulatorView(deviceLocation: model.deviceLocation).environmentObject(model)
                    } label: {
                        HStack {
                            Label("Flight simulator", systemImage: "location.viewfinder")
                                .font(.dsLabel).foregroundStyle(p.text)
                            Spacer()
                            Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                    }
                    .accessibilityIdentifier("settings-flight-simulator")
                    // Parks a hypothetical airplane over ground with landability data so the
                    // emergency path can be shown at a desk. Also publishes a FAKE position, and
                    // sits here for the same reason the simulator does.
                    NavigationLink {
                        DemoFlightView(deviceLocation: model.deviceLocation).environmentObject(model)
                    } label: {
                        HStack {
                            Label("Demo flight", systemImage: "dice")
                                .font(.dsLabel).foregroundStyle(p.text)
                            Spacer()
                            Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                    }
                    .accessibilityIdentifier("settings-demo-flight")
                    // Drag the airplane anywhere, set height and heading, watch the glide answer
                    // change. Publishes a FAKE position — same door, same refusals.
                    NavigationLink {
                        GlideBenchView(deviceLocation: model.deviceLocation).environmentObject(model)
                    } label: {
                        HStack {
                            Label("Glide bench", systemImage: "slider.horizontal.below.rectangle")
                                .font(.dsLabel).foregroundStyle(p.text)
                            Spacer()
                            Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                    }
                    .accessibilityIdentifier("settings-glide-bench")
                }
                NavigationLink {
                    NotamCredentialView(store: model.notams, palette: p)
                } label: {
                    HStack {
                        Label("NOTAM feed", systemImage: "bell.badge")
                            .font(.dsLabel).foregroundStyle(p.text)
                        Spacer()
                        Text(model.notams.credentialConfigured ? "key set" : "no key")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                        Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                }
                .accessibilityIdentifier("settings-notam-feed")
                NavigationLink {
                    ScrollView {
                        WhatsNewContent(entries: WhatsNew.visibleReleaseNotes)
                            .environmentObject(model)
                            .padding(16)
                    }
                    .background(p.bg)
                    .navigationTitle("What’s new")
                    .navigationBarTitleDisplayMode(.inline)
                } label: {
                    HStack {
                        Label("What’s new in Obelisk", systemImage: "sparkles")
                            .font(.dsLabel).foregroundStyle(p.text)
                        Spacer()
                        Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                }
                .accessibilityIdentifier("settings-whats-new")
                Text("See what changed in recent builds. The “What’s new” popup also appears once, automatically, after each update.")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
    }

    /// Count taps on the version row; the 7th unlocks the clearance test bench (with a firm haptic).
    /// Once unlocked it stays available — but a user who never taps 7 times never sees it.
    private func revealTestBenchAfterSevenTaps() {
        guard !model.diagnosticsEnabled else { return }
        versionTaps += 1
        if versionTaps >= 7 {
            model.diagnosticsEnabled = true
            Haptics.impact(.rigid)
        }
    }

    private func modelButton(_ id: String, _ label: String) -> some View {
        let p = model.palette
        let available = model.modelDownloaded(id)
        let isLoading = model.loadingModel == id
        // While a swap loads, highlight the model being loaded (optimistic) so the tap is reflected
        // instantly; otherwise highlight the model that's actually active.
        let isActive = isLoading || (model.loadingModel == nil && model.activeModel == id)
        return Button { model.switchModel(id) } label: {
            HStack(spacing: 6) {
                if isLoading { ProgressView().controlSize(.small).tint(p.bg) }
                Text(available ? (isLoading ? "\(label) — loading…" : label) : "\(label) — not downloaded")
                    .font(.dsLabelBold)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background(isActive ? p.accent : p.surfaceAlt)
            .foregroundStyle(isActive ? p.bg : p.text)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
        // Any in-flight compile locks the WHOLE picker: WhisperKit/CoreML compiles are heavy and
        // non-interruptible, and stacking picks mid-compile risked two multi-GB models resident at
        // once (OOM kill). This never wedges — `loadingModel` is cleared by the 30 s swap watchdog,
        // the 60 s initial-load watchdog, both load-task completions, and cancelModelLoad — so the
        // picker unlocks on its own even if a compile stalls. See AppModel.switchModel (task
        // chaining) for the in-code serialization this backs up.
        .disabled(!available || model.loadingModel != nil)
        .opacity(available ? 1 : 0.5)
    }

    private func backendButton(_ b: LLMBackend, _ label: String) -> some View {
        let p = model.palette
        return Button { model.llmBackend = b } label: {
            Text(label).font(.dsLabelBold)
                .frame(maxWidth: .infinity).padding(.vertical, 9)
                .background(model.llmBackend == b ? p.accent : p.surfaceAlt)
                .foregroundStyle(model.llmBackend == b ? p.bg : p.text)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
    }

    private func probePresentationButton(_ mode: WidgetStore.ProbePresentation) -> some View {
        let p = model.palette
        let on = model.widgetStore.probePresentation == mode
        return Button { model.widgetStore.probePresentation = mode } label: {
            Text(mode.label).font(.caption2.weight(.semibold))
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(on ? p.accent : p.surfaceAlt)
                .foregroundStyle(on ? p.bg : p.text)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("probe-presentation-\(mode.rawValue)")
    }

    private func sensitivityButton(_ s: GateSensitivity, _ label: String) -> some View {
        let p = model.palette
        return Button { model.gateSensitivity = s } label: {
            Text(label).font(.dsLabelSBold)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .background(model.gateSensitivity == s ? p.accent : p.surfaceAlt)
                .foregroundStyle(model.gateSensitivity == s ? p.bg : p.text)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
    }

    // MARK: Obelisk status

    /// Probe result, battery and filter state for the Obelisk.
    ///
    /// This is the only caller of `AppModel.refreshCockpitDevices()`, which shipped with none —
    /// `CockpitDeviceProbe` and the whole discovery sweep were dead code. It runs on appear and on a
    /// manual retry rather than on a timer: the appliance is one Wi-Fi hop away and the answer only
    /// changes when the pilot plugs something in or switches networks, so polling would spend battery
    /// to learn nothing.
    @ViewBuilder private func obeliskStatusRow(_ p: Palette) -> some View {
        let status = model.cockpitDevices.first { $0.kind == .obelisk }
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(p.border)
            HStack(spacing: 8) {
                if probingCockpit {
                    ProgressView().controlSize(.mini)
                    Text("Looking…").font(.dsLabelS).foregroundStyle(p.textDim)
                } else if let st = status {
                    Image(systemName: st.isUsable ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.dsLabelS).foregroundStyle(st.isUsable ? p.good : p.warn)
                    // `summary` is deliberately concrete about WHY — "not found" sends people to
                    // reboot routers when the fault is an unplugged adapter.
                    Text(st.summary).font(.dsLabelS).foregroundStyle(p.text)
                } else {
                    Text("Not checked yet").font(.dsLabelS).foregroundStyle(p.textDim)
                }
                Spacer(minLength: 0)
                Button {
                    Haptics.impact(.light)
                    Task { probingCockpit = true; await model.refreshCockpitDevices(); probingCockpit = false }
                } label: {
                    Text("Check").font(.dsLabelBold).foregroundStyle(p.accent)
                }
                .buttonStyle(.plainHaptic).disabled(probingCockpit)
                .accessibilityIdentifier("obelisk-check")
            }
            if let b = model.obeliskBattery, let pct = b.clampedPercent {
                HStack(spacing: 8) {
                    Image(systemName: b.charging == true ? "battery.100.bolt"
                                                         : (b.isLow ? "battery.25" : "battery.75"))
                        .font(.dsLabelS).foregroundStyle(b.isLow ? p.bad : p.textDim)
                    Text(batteryLine(b, pct: pct))
                        .font(.dsLabelS).foregroundStyle(b.isLow ? p.bad : p.textDim)
                    Spacer(minLength: 0)
                }
                .accessibilityIdentifier("obelisk-battery")
            }
            if let f = status?.health?.filter, f.enabled == true {
                // Worth stating rather than hiding: noise reduction tuned for a human listener can
                // chew up consonants and HURT recognition, so which stream is being served is a fact
                // that belongs in front of whoever is comparing accuracy.
                Text("Noise filter on\(f.preset.map { " (\($0))" } ?? "") — serving "
                     + (f.servingFiltered ? "filtered" : "raw") + " audio")
                    .font(.dsLabelS).foregroundStyle(p.textDim.opacity(0.85))
            }
        }
        .task {
            // One probe when the page opens, and only if we have not already got an answer.
            guard model.cockpitDevices.isEmpty, !probingCockpit else { return }
            probingCockpit = true
            await model.refreshCockpitDevices()
            probingCockpit = false
        }
    }

    /// "64% · 3.9 V · 2 h 10 m left" — only the parts the device actually reported.
    private func batteryLine(_ b: BatteryTelemetry, pct: Double) -> String {
        var bits = ["\(Int(pct.rounded()))%"]
        if b.charging == true { bits.append("charging") }
        if let v = b.voltage { bits.append(String(format: "%.2f V", v)) }
        if let m = b.minutesRemaining, m > 0 {
            bits.append(m >= 60 ? "\(m / 60) h \(m % 60) m left" : "\(m) m left")
        }
        if let t = b.temperatureC { bits.append(String(format: "%.0f°C", t)) }
        return bits.joined(separator: " · ")
    }
}
