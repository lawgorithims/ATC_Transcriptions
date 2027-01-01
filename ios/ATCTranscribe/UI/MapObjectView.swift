import SwiftUI

/// Tap-to-identify content: what the pilot tapped, its details, and the route actions (add /
/// insert-in-order / Direct-To / set endpoint / remove). Chromeless so it can be hosted either in the
/// home-map **side panel** (a floating widget on regular width) or in the compact **bottom sheet**
/// (`MapObjectSheet`). When a tap hits several things it opens on a chooser, then drills in. Read-only
/// for airspace and traffic.
struct MapObjectView: View {
    /// The approach plate whose "Activate" was tapped, with its coded candidates.
    struct ActivateTarget: Identifiable { let proc: AirportProcedure; let candidates: [CIFPProcedure]
                                          var id: String { proc.id } }
    @State private var activateTarget: ActivateTarget?
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var metars: MetarStore
    @EnvironmentObject var forecasts: ForecastStore
    @EnvironmentObject var tafs: TafStore
    let result: MapProbeResult
    var onCommit: () -> Void = {}      // called after an edit (the flight-plan change also redraws the map)
    var onClose: () -> Void = {}       // dismiss the panel/sheet after an action

    @State private var picked: IdentifiedObject?
    @State private var lastContact: Aircraft?      // the tapped aircraft as last received: see `trafficContact`
    @State private var tick = 0
    @State private var confirmDirect: IdentifiedObject?
    @State private var plate: AirportProcedure?    // the FAA plate being viewed full-screen
    @State private var climateTarget: ClimateTarget?
    // ForeFlight-style airport card: top tab + the Procedure sub-tab, plus which plates are mid-download
    // for the inline "Map" (send-to-map) button.
    @State private var airportTab: AirportTab = .info
    @State private var procTab: ProcTab = .approach
    @State private var wxTab: WxTab = .current
    @State private var sendingToMap: Set<String> = []
    // ITEM 28's two pilot-set conditions — see alternateMinima(_:). Persisted because a pilot who has
    // told the app the tower is shut should not have to say so again on the next field.
    @AppStorage("altmin.localWeather") private var altMinLocalWeather = true
    @AppStorage("altmin.towerOpen") private var altMinTowerOpen = true

    /// Top-level airport-card tabs (matches ForeFlight's Info / Weather / Runway / Procedure / NOTAM).
    private enum AirportTab: String, CaseIterable, Identifiable {
        case info, weather, runway, procedure, notam
        var id: String { rawValue }
        var label: String {
            switch self {
            case .info: return "Info"; case .weather: return "Weather"; case .runway: return "Runway"
            case .procedure: return "Procedure"; case .notam: return "NOTAM"
            }
        }
    }
    /// Procedure sub-tabs, each mapping to an `AirportProcedure.Category` of PLATE charts: Airport (field
    /// diagrams), Departure (DPs), Arrival (STARs), Approach, and Other (DVA / hot spots / takeoff &
    /// alternate minimums / LAHSO). Coded-procedure loading onto the route lives in the voice EFB, not here.
    private enum ProcTab: String, CaseIterable, Identifiable {
        case airport, departure, arrival, approach, other
        var id: String { rawValue }
        var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
        var category: AirportProcedure.Category {
            switch self {
            case .airport: return .airport; case .departure: return .departure
            case .arrival: return .arrival; case .approach: return .approach; case .other: return .other
            }
        }
    }

    /// Weather sub-tabs: live observations (METAR/TAF — not bundled yet) vs. NASA POWER historical
    /// climate (opens the charts). Split so the "current" gap is honest and the historical data is
    /// clearly separate, not mistaken for now.
    private enum WxTab: String, CaseIterable, Identifiable {
        case current, taf, forecast, historical
        var id: String { rawValue }
        var label: String {
            switch self {
            case .current:    return "METAR"
            case .taf:        return "TAF"
            case .forecast:   return "7-Day"
            case .historical: return "History"
            }
        }
    }

    /// Sheet payload for the Airport Climate card (`.sheet(item:)` works in both hosts — the
    /// floating side panel and the compact bottom sheet).
    private struct ClimateTarget: Identifiable {
        let ident: String
        let coord: Coord
        var id: String { ident }
    }

    /// The object to detail: the pick, else the sole probe hit (a multi-hit probe shows the chooser).
    private var object: IdentifiedObject? { picked ?? (result.objects.count == 1 ? result.objects.first : nil) }

    var body: some View {
        Group {
            if let obj = object { detail(obj) } else { chooser }
        }
        .onChange(of: model.aircraft, initial: true) { keepLastContact() }
        .onChange(of: object?.id) { keepLastContact() }
        .task(id: object?.id) {
            while object?.kind == .traffic, (try? await Task.sleep(for: .seconds(5))) != nil { tick += 1 }
        }
        .navigationTitle(object.map(title) ?? "What's here?")
        .navigationBarTitleDisplayMode(.inline)
        .tint(model.palette.accent)
        .alert("Go direct to \(confirmDirect?.ident ?? "")?", isPresented: directBinding) {
            Button("Go Direct", role: .destructive) { if let o = confirmDirect { model.directTo(o.ident); finish() } }
            Button("Cancel", role: .cancel) { confirmDirect = nil }
        } message: {
            Text(model.directToNote(confirmDirect?.ident ?? ""))
        }
        // The full approach/departure plate opens over the whole screen (its own "tab"), with the
        // frequencies, altitudes, minimums, and profile the coded waypoints can't show.
        .fullScreenCover(item: $plate) { proc in
            PlateViewer(procedure: proc, airport: plateAirport, palette: model.palette, deviceLocation: model.deviceLocation,
                        minimaStore: model.minima,
                        onSendToMap: { chart, url in
                            let shown = model.overlayPlate(chart, airport: plateAirport, pdf: url)
                            plate = nil              // the viewer covers the map and any message about it
                            if shown { onClose() }   // and the panel, so the map (with the plate) is visible
                        },
                        onClose: { plate = nil })
                .environmentObject(model)
                .environmentObject(metars)
        }
        .sheet(item: $activateTarget) { t in
            ActivateApproachSheet(candidates: t.candidates, contextLabel: t.proc.name)
                .environmentObject(model)
        }
        .sheet(item: $climateTarget) { target in
            // Pass the palette by value (not the whole model) so the climate sheet isn't re-rendered
            // by every live-data publish while it's open.
            AirportClimateView(palette: model.palette, theme: model.theme, ident: target.ident, coord: target.coord)
        }
    }

    /// The airport ident whose plate is open (the detailed airport object).
    private var plateAirport: String { object?.ident ?? "" }

    private func title(_ o: IdentifiedObject) -> String {
        if o.kind == .userPoint { return UserPoint.label(o.ident) }
        // A storm cell's `ident` is the internal key the layers diff on ("WST-7C", "RADAR-4390-0792").
        // `label` is what the pilot can look up on a bulletin or hear a controller say, and for a radar
        // cell it is the only description of it that exists anywhere.
        if o.kind == .convective, let l = o.cell?.label, !l.isEmpty { return l }
        return o.ident.isEmpty ? o.kind.label : o.ident
    }
    private var directBinding: Binding<Bool> {
        Binding(get: { confirmDirect != nil }, set: { if !$0 { confirmDirect = nil } })
    }

    // MARK: Disambiguation chooser

    private var chooser: some View {
        List {
            Section {
                ForEach(result.objects) { o in
                    Button { picked = o } label: {
                        HStack(spacing: 10) {
                            badge(o.kind)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(title(o))
                                    .font(.system(.body, design: .monospaced)).foregroundStyle(model.palette.text)
                                if let sub = subtitle(o) {
                                    Text(sub).font(.dsLabel).foregroundStyle(model.palette.textDim)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(model.palette.textDim)
                        }
                    }
                }
            } footer: { Text("Several things are here — pick one.") }
        }
        .scrollContentBackground(.hidden)
    }

    private func subtitle(_ o: IdentifiedObject) -> String? {
        switch o.kind {
        case .airport:   return NavMeta.airport(o.ident)?.name ?? "Airport"
        case .vor:       return NavMeta.navaid(o.ident)?.typeLabel ?? "Navaid"
        case .fix:       return "Fix"
        case .airspace:  return o.airspace.map { Self.airspaceTypeName($0.cls) }
        case .traffic:   return ["Traffic", trafficContact(o)?.aircraft.typeCode.flatMap(AircraftTypeNames.name)]
                                .compactMap { $0 }.joined(separator: " · ")
        case .userPoint: return "Dropped point"
        case .hazard:    return o.hazard?.category.label ?? "Hazard"
        case .tfr:       return o.tfr?.type.label ?? "TFR"
        case .airway:    return "Enroute airway"
        case .lzRisk:    return "Off-field landability"
        case .convective: return o.cell?.source == .radar ? "Thunderstorm — radar-derived" : "Thunderstorm"
        }
    }

    // MARK: Detail

    @ViewBuilder private func detail(_ o: IdentifiedObject) -> some View {
        if o.kind == .airport {
            airportCard(o)
        } else {
            nonAirportDetail(o)
        }
    }

    /// The original flat layout, kept for non-airport objects (fixes, navaids, airspace, traffic…).
    @ViewBuilder private func nonAirportDetail(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        List {
            Section {
                HStack(spacing: 12) {
                    badge(o.kind, large: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(o))
                            .font(.system(.title3, design: .monospaced).weight(.semibold)).foregroundStyle(p.text)
                        if let name = displayName(o) { Text(name).font(.subheadline).foregroundStyle(p.textDim) }
                    }
                    Spacer()
                }
            }
            if o.kind == .convective, let c = o.cell { convectiveVerdict(c) }
            // A dropped point is most often "what is the weather doing HERE": lead with the next hour.
            if o.kind == .userPoint, model.rainNowcastEnabled { RainNowcastSection(coord: o.coord) }
            infoSection(o)
            if o.kind == .hazard { hazardFooter }
            if o.kind == .tfr { tfrFooter }
            if o.kind == .convective { convectiveFooter }
            if o.kind == .lzRisk, let lz = o.lzSample { lzSection(lz) }
            actionSection(o)
        }
        .scrollContentBackground(.hidden)
    }

    // MARK: Airport card (ForeFlight-style tabs)

    @ViewBuilder private func airportCard(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        let summary = AirportSummary.make(o.ident)
        let metar = metars.metar(o.ident)
        List {
            Section {
                // ForeFlight-style header: the airport-diagram thumbnail (not a generic circle) plus the
                // critical pilot data — flight category, latest weather, key freqs, procedures, altitudes.
                HStack(alignment: .top, spacing: 12) {
                    // Tapping the diagram opens the full plate in the Plates tab (same hand-off as the
                    // Info-tab thumbnail) — the header image is the thing pilots try to tap first.
                    Button {
                        if let apd = Procedures.forAirport(o.ident).first(where: { $0.code == "APD" }) {
                            Haptics.impact(.light)
                            openDiagramInPlatesTab(apd, ident: o.ident)
                        }
                    } label: {
                        AirportDiagramImage(ident: o.ident, height: 96).environmentObject(model)
                    }
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("airport-header-diagram")
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(title(o))
                                .font(.system(.title3, design: .monospaced).weight(.semibold)).foregroundStyle(p.text)
                            FlightCategoryChip(metar: metar, dimmed: model.theme == .night)
                        }
                        if let name = displayName(o) {
                            Text(name).font(.dsLabel).foregroundStyle(p.textDim).lineLimit(1)
                        }
                        Text(metar?.summary ?? "Latest weather unavailable")
                            .font(.dsLabel).foregroundStyle(metar == nil ? p.textDim : p.text).lineLimit(2)
                        if !summary.keyFreqs.isEmpty {
                            Text(summary.keyFreqs.map { "\($0.label) \($0.value)" }.joined(separator: "  ·  "))
                                .font(.caption2.monospaced()).foregroundStyle(p.accent).lineLimit(1)
                        }
                        Text(airportDetailLine(summary))
                            .font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .onAppear {
                    metars.ensure([o.ident])             // header + Weather tab share the observation
                    model.noteAirportViewed(o.ident)     // feeds the Airports tab's "Recent" section
                }
                airportQuickActions(o)
            }
            Section {
                Picker("View", selection: $airportTab) {
                    ForEach(AirportTab.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
            }
            switch airportTab {
            case .info:
                // Diagram FIRST so it's visible the moment the card opens (the compact card otherwise
                // buries it below the Details rows, where the pilot never scrolls to find it).
                if o.kind == .airport {
                    AirportDiagramThumbnail(ident: o.ident) { apd in openDiagramInPlatesTab(apd, ident: o.ident) }
                }
                infoSection(o)
            case .weather:   weatherTab(o)
            case .runway:    runwayTab(o.ident)
            case .procedure: procedureTab(o.ident)
            case .notam:     notamTab(o.ident)
            }
        }
        .scrollContentBackground(.hidden)
        // Flush layout (per feedback): kill the tall default gaps between the header caption, the
        // Info/Weather/… tab picker, and each tab's first group.
        .listSectionSpacing(6)
    }

    /// Procedures · field elevation · pattern altitude — the header's bottom caption line.
    private func airportDetailLine(_ s: AirportSummary) -> String {
        var parts: [String] = []
        if !s.procedureTypes.isEmpty { parts.append(s.procedureTypes.joined(separator: " · ")) }
        if let e = s.elevationFt { parts.append("Field elevation \(e.grouped)′") }
        if let tpa = s.patternAltFt { parts.append("Pattern altitude \(tpa.grouped)′ (est)") }
        return parts.isEmpty ? "No published procedures" : parts.joined(separator: "   ·   ")
    }

    /// The compact action strip under the header (Direct-To / route endpoints), mirroring ForeFlight's
    /// "Direct To / Add to Route" buttons.
    private func airportQuickActions(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        return HStack(spacing: 8) {
            quickAction("Direct-To", "location.north.line") { confirmDirect = o }
            quickAction("Add", "plus.circle") { model.addToRoute(o.ident); finish() }
            quickAction("Dep", "airplane.departure") { model.setDeparture(o.ident); finish() }
            quickAction("Dest", "airplane.arrival") { model.setDestination(o.ident); finish() }
        }
        .padding(.top, 2)
        .foregroundStyle(p.accent)
    }

    private func quickAction(_ label: String, _ icon: String, _ act: @escaping () -> Void) -> some View {
        Button { Haptics.impact(.light); act() } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 15))
                Text(label).font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
    }

    // MARK: Airport-card tabs

    /// Weather = a Current / Historical split. Current holds live observations (METAR/TAF, not bundled
    /// yet — stated honestly) plus nearby EONET satellite hazards; Historical opens the NASA POWER
    /// climate charts. Nothing live is faked.
    @ViewBuilder private func weatherTab(_ o: IdentifiedObject) -> some View {
        Section {
            Picker("Weather", selection: $wxTab) {
                ForEach(WxTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
            .accessibilityIdentifier("weather-subtabs")
        }
        switch wxTab {
        case .current:
            if model.rainNowcastEnabled { RainNowcastSection(coord: o.coord) }
            currentWxSection(o); trendSection(o)
        case .taf:        tafSection(o)
        case .forecast:   forecastSection(o)
        case .historical: historicalWxSection(o)
        }
    }

    /// Current observations: the LIVE METAR (same MetarStore the Airports tab uses) — category chip,
    /// decoded summary, and the raw observation — plus nearby EONET satellite-observed hazards.
    /// Where the weather is GOING — the trend fitted across this station's recent observations, and
    /// what category that projects to. A pilot 45 minutes out needs the direction, not just the value.
    @ViewBuilder private func trendSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        if let t = metars.trend(o.ident), t.sampleCount >= 2 {
            Section("Trend") {
                HStack(spacing: 10) {
                    Image(systemName: trendIcon(t.direction))
                        .foregroundStyle(trendColor(t.direction, p)).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.summary).font(.callout).foregroundStyle(p.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("fitted across \(t.sampleCount) observations")
                            .font(.caption2).foregroundStyle(p.textDim)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityIdentifier("weather-trend")
                if let p1 = t.projected1h, let p2 = t.projected2h {
                    HStack(spacing: 14) {
                        projChip("now", t.current, p)
                        Image(systemName: "arrow.right").font(.caption2).foregroundStyle(p.textDim)
                        projChip("+1 hr", p1, p)
                        projChip("+2 hr", p2, p)
                        Spacer(minLength: 0)
                    }
                    .accessibilityIdentifier("weather-trend-projection")
                }
                if t.isSignificant {
                    Label("Conditions deteriorating quickly — recheck before departure.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(p.warn)
                }
                Text("A projection from the recent trend, not a forecast. Always check the TAF and an official briefing.")
                    .font(.caption2).foregroundStyle(p.textDim)
            }
        }
    }

    private func trendIcon(_ d: MetarTrend.Direction) -> String {
        switch d {
        case .improving:     return "arrow.up.right.circle.fill"
        case .deteriorating: return "arrow.down.right.circle.fill"
        case .steady:        return "equal.circle.fill"
        }
    }
    private func trendColor(_ d: MetarTrend.Direction, _ p: Palette) -> Color {
        switch d {
        case .improving:     return p.good
        case .deteriorating: return p.bad
        case .steady:        return p.textDim
        }
    }
    /// A small now / +1 hr / +2 hr category chip.
    private func projChip(_ label: String, _ cat: Metar.Category, _ p: Palette) -> some View {
        VStack(spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(p.textDim)
            Text(cat.rawValue).font(.caption2.weight(.bold))
                .foregroundStyle(Color(AirportSymbolRenderer.categoryColor(cat)))
        }
    }

    @ViewBuilder private func currentWxSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        Section("Current observations") {
            if let m = metars.metar(o.ident) {
                HStack(spacing: 10) {
                    FlightCategoryChip(metar: m, dimmed: model.theme == .night)
                    Text(m.summary).font(.callout).foregroundStyle(p.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .accessibilityIdentifier("weather-current-metar")
                if let raw = m.rawOb {
                    Text(raw).font(.caption2.monospaced()).foregroundStyle(p.textDim)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let t = m.obsEpoch {
                    KV("Observed", Self.relative.localizedString(for: Date(timeIntervalSince1970: TimeInterval(t)), relativeTo: Date()))
                }
            } else {
                switch metars.state(o.ident) {
                case .failed:
                    Label("Weather service unavailable — reopen to retry.", systemImage: "wifi.slash")
                        .font(.callout).foregroundStyle(p.textDim)
                        .accessibilityIdentifier("weather-current-failed")
                case .noReport:
                    Label("No current METAR reported at \(o.ident).", systemImage: "cloud")
                        .font(.callout).foregroundStyle(p.textDim)
                        .accessibilityIdentifier("weather-current-none")
                default:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Fetching the latest METAR…").font(.callout).foregroundStyle(p.textDim)
                    }
                    .accessibilityIdentifier("weather-current-loading")
                }
            }
        }
        let near = model.hazardEvents
            .map { ($0, Geo.nmBetween(o.coord, $0.point)) }
            .filter { $0.1 <= 200 }
            .sorted { $0.1 < $1.1 }
            .prefix(5)
        if !near.isEmpty {
            Section("Hazards nearby (NASA EONET)") {
                ForEach(Array(near), id: \.0.id) { ev, nm in
                    HStack(spacing: 10) {
                        Image(systemName: ev.category.glyph).foregroundStyle(EntityTint.color(.hazard, model.theme))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ev.title).font(.dsLabel).foregroundStyle(p.text).lineLimit(1)
                            Text(ev.category.label).font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                        Spacer()
                        Text(String(format: "%.0f nm", nm)).font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                }
            }
        }
        Section {} footer: {
            Text("METAR from aviationweather.gov (requires a connection). Hazards are satellite-observed (NASA EONET). Neither substitutes for an official weather briefing.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
        }
    }

    /// TAF (Terminal Aerodrome Forecast) — the airport's own forecast: the raw TAF plus each decoded
    /// forecast period (validity, wind, visibility, sky, weather). From aviationweather.gov.
    @ViewBuilder private func tafSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        Section("Terminal Aerodrome Forecast") {
            if let taf = tafs.taf(o.ident) {
                if let raw = taf.rawText, !raw.isEmpty {
                    Text(raw).font(.caption2.monospaced()).foregroundStyle(p.text)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("weather-taf-raw")
                }
                if let issued = taf.issued {
                    KV("Issued", Self.relative.localizedString(for: issued, relativeTo: Date()))
                }
            } else {
                switch tafs.state(o.ident) {
                case .failed:
                    Label("TAF service unavailable — reopen to retry.", systemImage: "wifi.slash")
                        .font(.callout).foregroundStyle(p.textDim)
                case .noReport:
                    Label("No TAF issued for \(o.ident) (not all fields publish one).", systemImage: "cloud")
                        .font(.callout).foregroundStyle(p.textDim)
                default:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Fetching the TAF…").font(.callout).foregroundStyle(p.textDim)
                    }
                }
            }
        }
        // Kick the fetch from THIS content-bearing section — it always renders ≥1 row, so onAppear fires
        // reliably. (Was on the empty footer Section below, whose onAppear never fired → the TAF tab was
        // stuck on the "Fetching…" spinner forever.) .task(id:) also re-fetches if the airport ident changes.
        .task(id: o.ident) { tafs.ensure([o.ident]) }
        if let periods = tafs.taf(o.ident)?.periods, !periods.isEmpty {
            Section("Forecast periods") {
                ForEach(Array(periods.enumerated()), id: \.offset) { _, per in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(per.header(lat: o.coord.lat, lon: o.coord.lon))
                            .font(.dsLabelBold).foregroundStyle(p.accent)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(per.summary).font(.dsLabelS).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        Section {} footer: {
            Text("TAF from aviationweather.gov — a forecast for the airport's immediate vicinity, valid 24–30 h. Not a substitute for an official briefing.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
        }
    }

    /// NWS 7-day outlook — day/night periods with temp, wind, and the short forecast (its own sub-tab).
    @ViewBuilder private func forecastSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        Section("7-day outlook (NWS)") {
            if let periods = forecasts.forecast(o.ident), !periods.isEmpty {
                ForEach(Array(periods.enumerated()), id: \.offset) { _, per in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(per.name).font(.dsLabelBold).foregroundStyle(p.text)
                            Text([per.shortForecast, per.windText.isEmpty ? nil : "Wind \(per.windText)"]
                                    .compactMap { $0 }.joined(separator: " · "))
                                .font(.dsLabelS).foregroundStyle(p.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Text(per.tempText)
                            .font(.callout.weight(.semibold).monospaced())
                            .foregroundStyle(per.isDaytime == true ? p.warn : p.accent)
                    }
                }
            } else {
                switch forecasts.state(o.ident) {
                case .failed:
                    Label("Outlook unavailable — reopen to retry.", systemImage: "wifi.slash")
                        .font(.dsLabel).foregroundStyle(p.textDim)
                case .empty:
                    Label("No NWS outlook for this location.", systemImage: "calendar")
                        .font(.dsLabel).foregroundStyle(p.textDim)
                default:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Fetching the outlook…").font(.dsLabel).foregroundStyle(p.textDim)
                    }
                }
            }
        }
        .onAppear { forecasts.ensure(o.ident, coord: o.coord) }
        Section {} footer: {
            Text("7-day outlook from the U.S. National Weather Service (api.weather.gov). Planning context, not an aviation forecast — always check the TAF and an official briefing.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
        }
    }

    /// Historical weather: opens the NASA POWER Airport Climate charts (windrose, best time of day,
    /// seasonal winds, density altitude) — decades of normals, clearly not current conditions.
    @ViewBuilder private func historicalWxSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        climateSection(o)
        Section {} footer: {
            Text("NASA POWER historical winds, seasonal normals & density altitude (decades of climatology) — planning context, not current weather. Always check current METAR/TAF.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
        }
    }

    /// Runway = coded runway pairs (CIFP) with true headings + lengths. Surface type isn't in the data.
    @ViewBuilder private func runwayTab(_ ident: String) -> some View {
        let p = model.palette
        let pairs = RunwayGeometry.pairs(from: CIFP.runways(airport: ident))
        if pairs.isEmpty {
            Section { emptyRow("No runway data", "No coded runways for \(ident) in this cycle.") }
        } else {
            Section("Runways (\(pairs.count))") {
                ForEach(pairs) { pair in
                    HStack(spacing: 10) {
                        Image(systemName: "airplane")
                            .rotationEffect(.degrees(pair.a.trueHeadingDeg - 90)).foregroundStyle(p.accent).font(.callout)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(RunwayGeometry.label(pair.a.designator)) / \(RunwayGeometry.label(pair.b.designator))")
                                .font(.dsHeadline).foregroundStyle(p.text)
                            Text(String(format: "%03.0f°T / %03.0f°T", pair.a.trueHeadingDeg, pair.b.trueHeadingDeg))
                                .font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                        Spacer()
                        if let l = pair.lengthFt { Text("\(l) ft").font(.dsLabel).foregroundStyle(p.textDim) }
                    }
                }
            }
        }
    }

    /// Procedure = ForeFlight-style sub-tabs. Airport/Departure/Arrival/Approach map to plate categories
    /// The obstacle departure and takeoff-minimums charts for this field, as direct buttons.
    ///
    /// ⚠️ THEY DO NOT LIVE IN THE SAME TAB. An ODP is chart code `ODP` and buckets under Departure with
    /// the named SIDs; takeoff minimums are a `MIN` chart whose NAME carries "TAKEOFF" and bucket under
    /// Other. Reading the code alone finds one and misses the other, which is why this matches on both.
    ///
    /// VCOA (visual climb over airport) is NOT a separate chart — measured, ZERO of the 24,078 charts in
    /// the bundled index name it. It is a paragraph inside the takeoff-minimums booklet, so the honest
    /// way to surface it is to put that booklet one tap away, which is exactly what this does. Claiming
    /// a "VCOA" button that opened the same PDF would imply a chart that does not exist.
    @ViewBuilder private func departureEssentials(_ ident: String) -> some View {
        let all = Procedures.forAirport(ident)
        let odp = all.first { $0.code == "ODP" }
        let takeoff = all.first { $0.code == "MIN" && $0.name.uppercased().contains("TAKEOFF") }
        if odp != nil || takeoff != nil {
            Section("Before you go") {
                if let odp { essentialRow(odp, title: "Obstacle departure", icon: "arrow.up.right") }
                if let takeoff {
                    essentialRow(takeoff, title: "Takeoff minimums", icon: "cloud.fog",
                                 note: "Includes any VCOA for this field")
                }
            }
        }
    }

    /// ITEM 28: this field's IFR alternate minimums, PARSED, on the arrival tab.
    ///
    /// The question a pilot asks of the booklet is not "what does it say" but "can I file this field as
    /// my alternate right now", and the answer turns on two things the app cannot know: whether local
    /// weather reporting is available and whether the tower is open. `airport.tower` carries a facility
    /// TYPE with no schedule, so both are ASKED, and an unanswered question is read as the restrictive
    /// case (see `AlternateMinima.usability`).
    ///
    /// ⚠️ BUILT AS A ViewBuilder ON THIS VIEW, NOT AS A CHILD `View`. A nested view that returns a
    /// `Section` into a `List` draws perfectly — separators, insets and all — but the List gives it one
    /// row's bounds and hit-testing stops there. Verified on the iPad: every toggle and the booklet row
    /// rendered correctly and NO TAP ON ANY OF THEM DID ANYTHING. `departureEssentials` above is the
    /// shape that works, so this matches it.
    @ViewBuilder private func alternateMinima(_ ident: String) -> some View {
        if let booklet = AlternateMinimaStore.booklet(for: ident) {
            Section("If you file this as an alternate") {
                essentialRow(booklet, title: "Alternate minimums", icon: "arrow.uturn.down.circle",
                             note: "Read for \(ident) — the booklet stays the authority")
                alternateMinimaBody(ident, booklet)
            }
            .onAppear { model.alternateMinima.ensure(booklet, ident: ident) }
        }
    }

    @ViewBuilder private func alternateMinimaBody(_ ident: String,
                                                  _ booklet: AirportProcedure) -> some View {
        let store = model.alternateMinima
        if !PlateStore.isCached(booklet) {
            alternateMinimaNote("Download the booklet to read this field's alternate minimums.")
        } else if store.isLoading(booklet, ident: ident) {
            alternateMinimaNote("Reading the booklet…")
        } else if let r = store.result(for: booklet, ident: ident) {
            if let refusal = r.refusal {
                alternateMinimaNote(refusal, tint: model.palette.bad)
            } else if let m = r.minima {
                // Both default to the PERMISSIVE state so a field with no restrictions is not
                // gratuitously red; the usability rule fails toward unusable when either is turned off.
                Toggle(isOn: $altMinLocalWeather) {
                    Text("Local weather reporting available")
                        .font(.dsLabel).foregroundStyle(model.palette.text)
                }
                .accessibilityIdentifier("altmin-weather-toggle")
                Toggle(isOn: $altMinTowerOpen) {
                    Text("Control tower open").font(.dsLabel).foregroundStyle(model.palette.text)
                }
                .accessibilityIdentifier("altmin-tower-toggle")
                ForEach(m.entries) { entry in alternateMinimaRow(entry, in: m) }
                if let all = m.footnotes[0], !all.isEmpty { alternateMinimaNote(all) }
            } else {
                // The FAA index names this booklet only for the fields it lists, so a field that was not
                // found is one the app could not match. It is never "standard minimums apply".
                alternateMinimaNote(AlternateMinimaStore.unmatchedNote, tint: model.palette.warn)
            }
        }
    }

    @ViewBuilder private func alternateMinimaRow(_ entry: AlternateMinima.Entry,
                                                 in m: AlternateMinima) -> some View {
        let p = model.palette
        let use = m.usability(entry, localWeatherAvailable: altMinLocalWeather,
                              towerOpen: altMinTowerOpen)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: use.isAuthorised ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.dsLabelS).foregroundStyle(use.isAuthorised ? p.good : p.bad)
                Text(entry.name).font(.dsLabelBold).foregroundStyle(p.text)
                Spacer(minLength: 4)
                // The STANDARD ceiling for this approach's class, which is what the entry modifies.
                Text("\(entry.standardCeilingFt)-2").font(.dsLabelS).foregroundStyle(p.textDim)
            }
            if case .notAuthorised(let why) = use {
                Text("Not authorised — \(why)").font(.dsLabelS).foregroundStyle(p.bad)
            }
            // EVERY condition is printed, including ones no toggle models.
            ForEach(Array(m.conditions(for: entry).enumerated()), id: \.offset) { _, c in
                Text(c.displayText).font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        .accessibilityIdentifier("altmin-entry")
    }

    @ViewBuilder private func alternateMinimaNote(_ s: String, tint: Color? = nil) -> some View {
        Text(s).font(.dsLabelS).foregroundStyle(tint ?? model.palette.textDim)
    }

    @ViewBuilder private func essentialRow(_ proc: AirportProcedure, title: String,
                                           icon: String, note: String? = nil) -> some View {
        let p = model.palette
        Button { Haptics.impact(.light); plate = proc } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.dsLabel).foregroundStyle(p.accent).frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.dsLabelBold).foregroundStyle(p.text)
                    Text(note ?? proc.name).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(2)
                }
                Spacer(minLength: 4)
                if PlateStore.isCached(proc) {
                    Image(systemName: "arrow.down.circle.fill").font(.dsLabelS).foregroundStyle(p.good)
                }
                Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
            }
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("departure-essential-\(proc.code)")
    }

    /// (each row shows saved state + a "Map" send-to-map button + tap-to-open). Other = the misc plate
    /// charts (DVA, hot spots, takeoff/alternate minimums, LAHSO).
    @ViewBuilder private func procedureTab(_ ident: String) -> some View {
        Section {
            Picker("Procedure", selection: $procTab) {
                ForEach(ProcTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
        }
        // BEFORE DEPARTING, the two charts a pilot must have looked at are the obstacle departure and
        // the takeoff minimums — and they were buried: an ODP files under "Departure" among the named
        // SIDs, and takeoff minimums under "Other" among hot spots and alternate minima. 3,137 of the
        // 3,197 charted airports (98%) publish at least one of them, so promoting them is not a
        // special case, it is the common one.
        if procTab == .departure { departureEssentials(ident) }
        // ARRIVING, the equivalent buried chart is the alternate minimums booklet — filed under "Other"
        // among hot spots, and unreadable as a chart anyway because one booklet covers up to 145
        // airports. Parsed, it answers the actual question in place. 2,052 of the charted airports are
        // listed in one.
        if procTab == .arrival { alternateMinima(ident) }
        let items = Procedures.forAirport(ident).filter { $0.category == procTab.category }
        if items.isEmpty {
            Section { emptyRow("No charts", "No \(procTab.label.lowercased()) charts for \(ident) this cycle.") }
        } else {
            Section("\(items.count) chart\(items.count == 1 ? "" : "s")") {
                ForEach(items) { procedurePlateRow($0, ident: ident) }
            }
        }
    }

    /// One plate row with the inline "Map" (send-to-map) button + saved/auto-align state. Tap the name
    /// to open the full page; tap Map to overlay it on the map (downloading first if needed).
    private func procedurePlateRow(_ proc: AirportProcedure, ident: String) -> some View {
        let p = model.palette
        let cached = PlateStore.isCached(proc)
        let auto = PlateGeoref.lookup(pdf: proc.pdf) != nil
        let sending = sendingToMap.contains(proc.id)   // per-row id, not proc.pdf (siblings can share a filename)
        return HStack(spacing: 8) {
            Button { Haptics.impact(.light); plate = proc } label: {
                HStack(spacing: 7) {
                    ProcedureTypeBadge(procedure: proc, palette: p)
                    Text(proc.name).font(.callout).foregroundStyle(p.text).lineLimit(2)
                    if auto { Image(systemName: "scope").font(.dsLabelS).foregroundStyle(p.good) }  // auto-aligns
                    Spacer(minLength: 4)
                    Text(cached ? "SAVED" : "NOT SAVED")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(cached ? p.good : p.textDim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            // Send-to-map is georef-only (overlayPlate refuses plates without one): the Map button
            // simply isn't offered on schematic plates (SIDs/STARs/minimums) — the scope icon above
            // already marks which plates auto-align.
            if auto {
                Button { sendPlateToMap(proc, ident: ident) } label: {
                    HStack(spacing: 3) {
                        if sending { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "square.on.square").font(.dsLabelS) }
                        Text("Map").font(.dsLabelSBold)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Capsule().fill(p.accent.opacity(0.16)))
                    .foregroundStyle(p.accent)
                }
                .buttonStyle(.plainHaptic).disabled(sending)
                .accessibilityIdentifier("plate-send-to-map")
            }
            // ACTIVATE — only on APPROACH plates that resolve to a coded procedure. Loads the approach
            // into the flight plan (after asking how to join it) and arms the missed approach.
            if proc.category == .approach {
                let coded = activateCandidates(for: proc, ident: ident)
                if !coded.isEmpty {
                    Button { Haptics.impact(.light); activateTarget = ActivateTarget(proc: proc, candidates: coded) } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "paperplane.circle").font(.dsLabelS)
                            Text("Activate").font(.dsLabelSBold)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Capsule().fill(p.good.opacity(0.18)))
                        .foregroundStyle(p.good)
                    }
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("plate-activate-approach")
                }
            }
        }
    }

    /// The coded approaches an approach PLATE maps to, best first (see ApproachActivation.matchPlate).
    private func activateCandidates(for proc: AirportProcedure, ident: String) -> [CIFPProcedure] {
        let coded = CIFP.approaches(airport: ident)
        guard !coded.isEmpty else { return [] }
        let ranked = ApproachActivation.matchPlate(
            plateName: proc.name, runway: PlatesTabView.runway(of: proc.name),
            candidates: coded.map { (ident: $0.ident, name: $0.name, runway: $0.runway) })
        return ranked.compactMap { r in coded.first { $0.ident == r.ident } }
    }

    /// Download the plate if needed, overlay it on the map, then dismiss the panel so the map shows it.
    private func sendPlateToMap(_ proc: AirportProcedure, ident: String) {
        Haptics.impact(.medium)
        if PlateStore.isCached(proc), let url = PlateStore.localURL(proc) {
            if model.overlayPlate(proc, airport: ident, pdf: url) { onClose() }
            return
        }
        sendingToMap.insert(proc.id)
        Task { @MainActor in
            let url = await PlateStore.ensureOnDisk(proc)
            sendingToMap.remove(proc.id)
            guard let url else {                       // offline / fetch failed → leave the panel open
                model.say("Could not download that plate. Check your connection.",
                          icon: "wifi.exclamationmark", tone: .warn)
                return
            }
            if model.overlayPlate(proc, airport: ident, pdf: url) { onClose() }
        }
    }

    /// NOTAMs for this aerodrome, with the ones bearing on the approach in use pinned. The runway comes
    /// from the ACTIVE approach when there is one — that is what "relevant to the procedure" means —
    /// and is empty otherwise, which the classifier reads as "everything at this field applies".
    @ViewBuilder private func notamTab(_ ident: String) -> some View {
        Section {
            NotamPanel(airport: ident,
                       runway: model.activeApproach?.airport.caseInsensitiveCompare(ident) == .orderedSame
                           ? (model.activeApproach?.runway ?? "") : "",
                       store: model.notams,
                       palette: model.palette)
                .padding(.vertical, 4)
        }
    }

    private func emptyRow(_ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(model.palette.text)
            Text(sub).font(.dsLabelS).foregroundStyle(model.palette.textDim)
        }
    }

    /// Historical winds + density altitude for an airport (NASA POWER climatology) — one row that
    /// opens the Airport Climate sheet. Fetched on first open, cached forever.
    private func climateSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        return Section("Climate") {
            Button {
                Haptics.impact(.light)
                climateTarget = ClimateTarget(ident: o.ident, coord: o.coord)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "wind").foregroundStyle(p.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Airport Climate").font(.callout).foregroundStyle(p.text)
                        Text("Windrose · best time of day · seasonal winds · density altitude")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.dsLabelS).foregroundStyle(p.textDim)
                }
            }
            .buttonStyle(.plainHaptic).accessibilityIdentifier("airport-climate")
        }
    }

    private func displayName(_ o: IdentifiedObject) -> String? {
        switch o.kind {
        case .airport:   return NavMeta.airport(o.ident)?.name
        case .vor:       return NavMeta.navaid(o.ident).flatMap { m in [m.name, m.typeLabel].compactMap { $0 }.joined(separator: " · ") }
        // Class B/C/D names are airport-derived words ("BOSTON" → "Boston"); SUA names are FAA
        // identifiers/acronyms ("ABEL EAST MOA", "W-102H") that .capitalized would mangle — keep verbatim.
        case .airspace:  return o.airspace.map { ["B", "C", "D"].contains($0.cls) ? $0.name.capitalized(with: .current) : $0.name }
        case .traffic:   return trafficContact(o)?.aircraft.typeCode.flatMap(AircraftTypeNames.name) ?? "Live traffic"
        case .fix:       return "Reporting point / RNAV fix"
        case .userPoint: return "Custom point on the map"
        case .hazard:    return "Satellite-observed — NASA EONET"
        case .tfr:       return "Temporary Flight Restriction — FAA"
        case .airway:    return "Enroute airway — file it between two of its fixes"
        case .lzRisk:    return "Advisory ground assessment — not a landing recommendation"
        case .convective: return "Thunderstorm cell"
        }
    }

    @ViewBuilder private func infoSection(_ o: IdentifiedObject) -> some View {
        let p = model.palette
        Section("Details") {
            switch o.kind {
            case .airport:
                if let e = NavMeta.airport(o.ident)?.elevationFt { KV("Elevation", "\(e) ft") }
                KV("Position", coordText(o.coord))
                if let ctx = BundledAirportContextSource.lookup(o.ident) {
                    if !ctx.runways.isEmpty { KV("Runways", ctx.runways.joined(separator: " · ")) }
                    ForEach(freqRows(ctx.frequencies), id: \.label) { row in KV(row.label, row.value) }
                }
                bearingRow(o.coord)
            case .vor:
                if let m = NavMeta.navaid(o.ident) {
                    KV("Type", m.typeLabel)
                    if let f = m.frequencyText { KV("Frequency", f) }
                }
                KV("Position", coordText(o.coord))
                bearingRow(o.coord)
            case .fix, .userPoint:
                KV("Position", coordText(o.coord))
                bearingRow(o.coord)
            case .airspace:
                if let a = o.airspace {
                    KV("Type", Self.airspaceTypeName(a.cls))
                    KV("Floor", a.floorLimit.ft == nil ? "See chart" : Self.altText(a.floorLimit.ft, agl: a.floorLimit.agl))
                    KV("Ceiling", a.ceilingLimit.ft == nil ? "See chart" : Self.altText(a.ceilingLimit.ft, agl: a.ceilingLimit.agl))
                    if let note = Self.airspaceExplanation(a.cls) {
                        Text(note).font(.dsLabel).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .traffic:
                trafficRows(o, tick: tick)
            case .hazard:
                if let ev = o.hazard {
                    KV("Category", ev.category.label)
                    if let mag = ev.magnitudeText { KV(ev.magnitudeLabel, mag) }
                    if ev.updatedAt > .distantPast {
                        KV("Last updated", Self.relative.localizedString(for: ev.updatedAt, relativeTo: Date()))
                    }
                }
                KV("Position", coordText(o.coord))
                bearingRow(o.coord)
            case .tfr:
                if let t = o.tfr {
                    HStack(spacing: 8) {
                        Text(t.type.label).font(.dsHeadline).foregroundStyle(p.text)
                        Spacer(minLength: 0)
                        Self.tfrStatusChip(t)
                    }
                    // WHY the restriction exists — parsed from the NOTAM text (nil = not parsed → hidden).
                    if let reason = t.reason {
                        Text(reason).font(.dsLabel).foregroundStyle(p.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    // Envelope across the NOTAM's areas; flagged when the per-area bands differ so the
                    // pilot knows to read the full NOTAM rather than trust one number for every ring.
                    KV("Floor", Self.tfrLimit(t.floorFt, agl: t.floorAGL, varies: t.altitudesVaryByArea))
                    KV("Ceiling", Self.tfrLimit(t.ceilingFt, agl: t.ceilingAGL, varies: t.altitudesVaryByArea))
                    if let eff = t.effective { KV("Effective", Self.tfrTime(eff, at: o.coord)) }
                    if let exp = t.expires { KV("Expires", Self.tfrTime(exp, at: o.coord)) }
                    let where_ = [t.facility, t.state].compactMap { $0 }.joined(separator: " · ")
                    if !where_.isEmpty { KV("Center", where_) }
                    KV("NOTAM", t.id)
                    if !t.title.isEmpty {
                        Text(t.title).font(.dsLabel).foregroundStyle(p.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    // The definitive "what it's about": the official FAA NOTAM page (full text + graphic).
                    if let url = Self.tfrDetailURL(t.id) {
                        Link(destination: url) {
                            Label("View full NOTAM at tfr.faa.gov", systemImage: "arrow.up.forward.square")
                                .font(.callout)
                        }
                        .accessibilityIdentifier("tfr-notam-link")
                    }
                    Text("Awareness only — confirm against an official briefing.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
                bearingRow(o.coord)
            case .airway:
                KV("Route", o.ident)
                KV("Kind", Self.airwayKindName(o.ident))
                // Area-scoped: the East Coast V1 and the Hawaii V1 are different airways with different
                // MEAs — look up the one that was actually tapped (defaults to USA for older tap paths).
                let alt = Airways.altitudes(of: o.ident, area: o.airwayArea ?? "USA")
                if let lo = alt.meaLow {
                    // MEA varies by segment — show the coded range across the whole airway.
                    KV("Minimum enroute alt", alt.meaHigh.map { hi in
                        hi == lo ? "\(lo.grouped)′" : "\(lo.grouped)–\(hi.grouped)′ (varies by segment)"
                    } ?? "\(lo.grouped)′")
                }
                if let maa = alt.maa { KV("Maximum authorized", Self.altText(maa)) }
                Text("To file it, type the airway between two of its fixes in the route — e.g. “GDM \(o.ident) ORW”.")
                    .font(.dsLabel).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            case .lzRisk:
                // The numbers and the reasoning both live in `lzSection`, which is rendered as its
                // own Section below the identity block — this case only carries the position.
                KV("Position", coordText(o.coord))
                bearingRow(o.coord)
            case .convective:
                if let c = o.cell {
                    // The pilot's own units, from the banner's formatter: flight levels above 18,000.
                    KV("Tops", c.topsFtMSL.map { ConvectiveAlertText.altitudeText($0) } ?? "Not stated")
                    // nil base means the hazard reaches the ground — a stated fact, not a gap — and so
                    // does a stated zero, which is what the AWC feed sends for most cells.
                    KV("Base", ConvectiveAlertText.baseLine(c.baseFtMSL))
                    KV("Movement", ConvectiveAlertText.motionLine(c))
                    // A bulletin is ISSUED and a radar frame is OBSERVED. The distinction is not
                    // pedantry: one is a forecaster's judgement with a validity period, the other is a
                    // measurement two minutes old that nobody has looked at.
                    KV(c.source == .radar ? "Observed" : "Issued", Self.tfrTime(c.observedAt, at: o.coord))
                    // Its own row rather than appended to the time, because it is the number that
                    // decides how much of the rest of this card to believe.
                    KV("Age", ConvectiveAlertText.observedAgeText(c, now: Date()))
                    KV("Valid until", Self.tfrTime(c.validUntil, at: o.coord)
                        + (c.isExpired(at: Date()) ? " · expired, carried forward" : ""))
                    if c.topsFtMSL == nil {
                        Text("No top was stated. That is a gap in the product, not a low cell — treat it as reaching higher than you are until something says otherwise.")
                            .font(.dsLabel).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // Named, not hidden, exactly as on the banner: what this reads determines what it
                    // can miss, and that now varies per cell.
                    Text(ConvectiveAlertText.sourceLine(c))
                        .font(.dsLabel).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("storm-card-source")
                }
                bearingRow(o.coord)
            }
        }
        .foregroundStyle(p.text)
    }

    /// Human name for an airway ident's class: V = low-altitude Victor, J = high-altitude Jet,
    /// T/Q = RNAV (low/high).
    static func airwayKindName(_ ident: String) -> String {
        switch ident.first {
        case "V": return "Victor airway (low altitude)"
        case "J": return "Jet route (high altitude)"
        case "Q": return "RNAV Q-route (high altitude)"
        case "T": return "RNAV T-route (low altitude)"
        default:  return "Enroute airway"
        }
    }

    /// EONET events are satellite observations — awareness context, not a briefing product.
    /// The off-field landability read for one spot, and — the point of the whole exercise — the
    /// RULES that produced it, in evaluation order.
    ///
    /// A score a pilot cannot interrogate is a score they cannot calibrate against, so every veto
    /// and cap here names itself. The wording is deliberate throughout: "candidate ground", never
    /// "safe"; "excluded", not "unlandable" as though we had surveyed it.
    @ViewBuilder private func lzSection(_ lz: LZSampleInfo) -> some View {
        Section("Off-field landability") {
            if lz.vetoed {
                KV("Assessment", "Excluded")
            } else {
                KV("Candidate score", "\(lz.score) / 100")
            }
            KV("Surface", LZPack.className(lz.surfaceClass))
            if let s = lz.slopeDeg { KV("Slope", String(format: "%.1f°", s)) }
            else { KV("Slope", "no elevation data") }
            if let r = lz.roughM { KV("Roughness", String(format: "%.2f m", r)) }
            KV("Hazard field", String(format: "%.0f%%", lz.hazard * 100))
            // NOT a percentage: `conf` is one fixed value per source rule (NLCD, NWI, canopy),
            // never a per-pixel measurement, and printing it as "62%" read as one.
            KV("Land cover", "30 m satellite classification, not field-verified")
            if lz.coarseTerrain {
                KV("Elevation source", "10 m (no lidar) — roughness unknown")
            }
        }

        if !lz.rules.isEmpty {
            Section("Why") {
                ForEach(Array(lz.rules.enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .top, spacing: 8) {
                        Text(r.kind == .veto ? "EXCLUDED" : (r.kind == .cap ? "CAP" : "NOTE"))
                            .font(.dsLabelS.monospaced())
                            .foregroundStyle(r.kind == .flag ? model.palette.textDim
                                                             : model.palette.text)
                            .frame(width: 74, alignment: .leading)
                        Text(r.cap.map { "\(r.text) (max \($0))" } ?? r.text)
                            .font(.dsLabelS)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        Section {
        } footer: {
            Text("ADVISORY ONLY — scored candidate ground, not a landing recommendation. Surface "
                 + "condition, fences, livestock and current obstructions are not modelled. Absence "
                 + "of a depicted hazard is not evidence that none is there. PIC judgment is final.")
                .font(.dsLabelS)
                .foregroundStyle(model.palette.textDim)
        }
    }

    private var hazardFooter: some View {
        Section {
        } footer: {
            Text("Satellite-observed by NASA EONET. Not a substitute for official NOTAMs, TFRs, or weather briefings.")
                .font(.dsLabelS)
                .foregroundStyle(model.palette.textDim)
        }
    }

    /// TFRs are awareness context pulled from tfr.faa.gov — always confirm against an official briefing.
    private var tfrFooter: some View {
        Section {
        } footer: {
            let stale = model.tfrsUpdatedAt.map { Self.relative.localizedString(for: $0, relativeTo: Date()) }
            let noShape = model.tfrStatus.unmapped.count
            let unmapped = noShape == 0 ? "" : " \(noShape) more \(noShape == 1 ? "is" : "are") listed without a boundary and cannot be drawn."
            Text("FAA TFR feed\(stale.map { ", updated \($0)" } ?? "").\(unmapped) Boundaries are approximate — confirm against the official NOTAM before flight.")
                .font(.dsLabelS)
                .foregroundStyle(model.palette.textDim)
        }
    }

    /// What the ALERT concluded about the tapped cell — the first section on the card, because it is
    /// the only one that answers "why am I being shown this".
    ///
    /// The headline and the detail are `ConvectiveAlertText.headline` / `.detail`, the same two
    /// functions the banner renders, for the same reason both map engines take their geometry from
    /// `ConvectiveCellDraw`: a card and a banner describing one storm differently is worse than either
    /// of them alone. So the card inherits the whole wording, the AIM clearance clause included.
    ///
    /// The verdict and the dismissal are ORTHOGONAL, and the first version of this got that wrong.
    /// It read `if let threat … else if dismissed …`, which made the dismissed branch unreachable in
    /// the one case that matters: a dismissed cell still threatens, so the recompute returns a record,
    /// so the card took the first branch and never offered Restore — exactly when the pilot needs it.
    /// They are two independent facts about the same cell and the section states both.
    ///
    /// The verdict is either a warning in the banner's own words, or "no warning raised" — said as a
    /// statement about the projection and its window, never as a claim that the cell is harmless.
    /// The dismissal note is added underneath when the banner has been silenced for this bulletin,
    /// because the outline stays behind and that is precisely when a pilot taps it.
    @ViewBuilder private func convectiveVerdict(_ c: ConvectiveCell) -> some View {
        let p = model.palette
        let threat = model.convectiveThreat(for: c)
        let dismissed = model.convectiveDismissal(of: c, threat: threat)
        Section("Warning") {
            if let t = threat {
                Text(ConvectiveAlertText.headline(t))
                    .font(.dsHeadline)
                    .foregroundStyle(t.kind == .penetration ? p.bad : p.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("storm-card-headline")
                Text(ConvectiveAlertText.detail(t))
                    .font(.dsLabel).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("storm-card-detail")
            } else if AppModel.isPastAlerting(c, now: Date()) {
                // The alert ignores a cell this old, so "stays clear of it" would be a claim nobody checked.
                Text("Out of date").font(.dsHeadline).foregroundStyle(p.warn)
                    .accessibilityIdentifier("storm-card-expired")
                Text("This report expired \(HazardFeedState.ageText(c.validUntil, now: Date())) ago and has not been updated. The outline is its last known position. No warnings are given for it.")
                    .font(.dsLabel).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.presentPosition == nil {
                Text("Not checked").font(.dsHeadline).foregroundStyle(p.warn)
                    .accessibilityIdentifier("storm-card-no-position")
                Text("There is no GPS position, so this storm cannot be compared with your track.")
                    .font(.dsLabel).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No warning raised").font(.dsHeadline).foregroundStyle(p.text)
                    .accessibilityIdentifier("storm-card-quiet")
                if let old = model.lastPositionNote() {
                    Text("\(old). Checked from there.").font(.dsLabel).foregroundStyle(p.warn)
                }
                Text("Your projected track over the next \(Int(ConvectiveAlert.lookAheadMin)) minutes stays more than \(Int(ConvectiveAlert.avoidNm)) NM clear of this cell, or clears its top by the margin AIM 7-1-28 asks for. It is drawn because it is close enough to matter if the track changes — yours or its own.")
                    .font(.dsLabel).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let dismissed {
                Text(ConvectiveAlertText.dismissedNote(dismissed))
                    .font(.dsLabel).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("storm-card-dismissed")
                actionRow("Restore this warning", "bell.badge") {
                    model.restoreConvectiveAlert(c); onClose()
                }
            }
        }
    }

    /// What the storm layer is, and the one number a pilot should leave the card with.
    ///
    /// The AIM figure lives here rather than in the warning above, which has to be readable at a
    /// glance; and the extrapolation is named rather than implied, because every position on this card
    /// is the output of one — see `ConvectiveCellDraw`.
    private var convectiveFooter: some View {
        Section {
        } footer: {
            Text("The outline is extrapolated from the product's own motion vector to the moment the alert last ran; the age above says how far that is being pushed. AIM 7-1-28 asks for \(Int(ConvectiveAlert.avoidNm)) NM from any thunderstorm identified as severe or giving an intense radar echo. Awareness only — no substitute for airborne radar or an official briefing.")
                .font(.dsLabelS)
                .foregroundStyle(model.palette.textDim)
        }
    }

    private static let relative = RelativeDateTimeFormatter()

    /// `tick` only makes the card draw again: with no feed and no GPS nothing else would let the ages on it grow.
    @ViewBuilder private func trafficRows(_ o: IdentifiedObject, tick: Int) -> some View {
        let contact = trafficContact(o)
        // Never the place it was tapped at: the aircraft has left there, and can be heard without a position.
        let at = contact == nil ? o.coord : contact?.aircraft.coordinate
        if let contact {
            // A contact that dropped out keeps what it last sent. It is not measured against you: both have moved.
            ForEach(TrafficDetails.rows(for: contact.aircraft, own: contact.isLive ? model.ownAltitudes : OwnAltitudes(),
                                        now: model.trafficClock)) { row in
                KV(row.label, row.value)
            }
        }
        KV("Position", at.map(coordText) ?? "Not known")
        if contact?.isLive == true {
            if let at { bearingRow(at) }
        } else if contact.map({ TrafficDetails.isGone($0.aircraft, now: model.trafficClock) }) ?? true {
            Text("Not in the current traffic data. These are the last values received.")
                .font(.dsLabelS).foregroundStyle(model.palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let url = TrafficDetails.faaRegistryURL(contact?.aircraft.registration) {
            Link(destination: url) {
                Label("Owner, year and serial at faa.gov", systemImage: "arrow.up.forward.square")
                    .font(.callout)
            }
            .accessibilityIdentifier("traffic-registry-link")
        }
    }

    /// The tapped aircraft as it is now, so an open card keeps up with it; else as it was last received.
    private func trafficContact(_ o: IdentifiedObject) -> (aircraft: Aircraft, isLive: Bool)? {
        if let now = model.aircraft.first(where: { isTapped($0, o) }) { return (now, true) }
        if let last = lastContact, isTapped(last, o) { return (last, false) }
        return o.traffic.map { ($0, false) }
    }

    /// Matched by ICAO address. A callsign can change in flight, and two aircraft can lack one.
    private func isTapped(_ ac: Aircraft, _ o: IdentifiedObject) -> Bool {
        o.traffic.map { $0.hex == ac.hex } ?? (ac.label == o.ident)
    }

    private func keepLastContact() {
        guard let o = object, o.kind == .traffic, let now = model.aircraft.first(where: { isTapped($0, o) }) else { return }
        lastContact = now
    }

    /// Bearing + distance FROM ownship TO the object — omitted when there's no position, and named for
    /// what it is measured from when that is no longer where the aircraft is.
    @ViewBuilder private func bearingRow(_ c: Coord) -> some View {
        if let own = model.presentPosition {
            let old = model.presentPositionIsOld
            KV(old ? "From last GPS position" : "From you", String(format: "%03.0f°T · %.0f nm", Geo.bearing(own, c), Geo.nmBetween(own, c)))
        }
    }

    // MARK: Actions

    @ViewBuilder private func actionSection(_ o: IdentifiedObject) -> some View {
        if o.kind.isRoutable {
            Section("Flight plan") {
                actionRow("Add to route", "plus.circle") { model.addToRoute(o.ident); finish() }
                actionRow("Insert in order", "arrow.turn.down.right") {
                    let resolved = RouteResolver.resolve(model.flightPlan?.fullRoute ?? []).points
                    model.insertInRoute(o.ident, at: o.coord, resolved: resolved); finish()
                }
                actionRow("Direct-To", "location.north.line") { confirmDirect = o }
                if o.kind == .airport {
                    actionRow("Set as departure", "airplane.departure") { model.setDeparture(o.ident); finish() }
                    actionRow("Set as destination", "airplane.arrival") { model.setDestination(o.ident); finish() }
                }
                if o.onRoute {
                    actionRow("Remove from route", "minus.circle", role: .destructive) { model.removeFromRoute(o.ident); finish() }
                }
            }
        }
    }

    private func actionRow(_ label: String, _ icon: String, role: ButtonRole? = nil, _ act: @escaping () -> Void) -> some View {
        Button(role: role) { Haptics.impact(.medium); act() } label: {
            Label(label, systemImage: icon).font(.callout)
        }
    }

    private func finish() { onCommit(); onClose() }

    /// Open the tapped airport's diagram full-page in the Plates tab (the same hand-off `--preview-plate-full`
    /// uses): pin the airport, queue the plate for the viewer, switch tabs, and dismiss this card.
    private func openDiagramInPlatesTab(_ apd: AirportProcedure, ident: String) {
        model.platesAirport = ident
        model.previewPlatePdf = apd.pdf
        model.selectedTab = .plates
        onClose()
    }

    // MARK: Bits

    private func coordText(_ c: Coord) -> String { String(format: "%.4f, %.4f", c.lat, c.lon) }

    /// Friendly name for an airspace class/type code (class airspace + special use + TFR).
    static func airspaceTypeName(_ cls: String) -> String {
        switch cls {
        case "B", "C", "D": return "Class \(cls) airspace"
        case "R":   return "Restricted Area"
        case "P":   return "Prohibited Area"
        case "W":   return "Warning Area"
        case "A":   return "Alert Area"
        case "MOA": return "Military Operations Area"
        case "TFR": return "Standing National Defense TFR"
        default:    return "Airspace"
        }
    }

    /// A one-line plain-English "what this area is about" for a special-use area, so a tapped red block
    /// isn't just a name + altitudes. nil for plain controlled airspace (Class B/C/D need no caveat).
    static func airspaceExplanation(_ cls: String) -> String? {
        switch cls {
        case "R":   return "Flight restricted when active (hazards such as artillery, aerial gunnery, or guided missiles). Check NOTAMs / the controlling agency before entering."
        case "P":   return "Flight prohibited at all times (national security or welfare). Do not enter."
        case "W":   return "Over international waters — activity that may be hazardous to aircraft. Non-regulatory, but avoid when active."
        case "A":   return "High volume of pilot training or unusual aerial activity. Remain vigilant; not regulatory."
        case "MOA": return "Military training activity when active. VFR may transit with caution; confirm status with the controlling agency."
        case "TFR": return "A PERMANENT charted national-defense restriction — not a live NOTAM, so it has no reason or effective times to show. Live TFRs are drawn separately and tap through to their NOTAM. Confirm the active NOTAM before flight."
        default:    return nil
        }
    }
    /// Feet → a readable floor/ceiling (Surface / Unlimited / FLxxx / value, marked when above ground).
    static func altText(_ ft: Int?, agl: Bool = false) -> String {
        guard let ft else { return "—" }
        if ft >= 99_999 { return "Unlimited" }
        if ft <= 0 { return "Surface" }
        if agl { return "\(ft.formatted()) ft AGL" }
        if ft >= 18_000 { return "FL\(ft / 100)" }
        return "\(ft) ft"
    }

    /// One end of a TFR's altitudes: "400 ft AGL", "FL180 · varies by area", or "Varies by area" when the
    /// areas mix AGL and MSL and so have no single limit.
    static func tfrLimit(_ ft: Int?, agl: Bool?, varies: Bool) -> String {
        guard varies else { return altText(ft, agl: agl == true) }
        return ft == nil ? "Varies by area" : altText(ft, agl: agl == true) + " · varies by area"
    }

    /// Absolute TFR time in UTC ("Jul 17 2026, 04:39Z") — NOTAM windows are published in Zulu; the year is
    /// shown so a window straddling the year boundary is unambiguous.
    private static let tfrDF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d yyyy, HH:mm"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    /// "Jul 17 2026, 04:39Z · 12:39 AM EDT" — Zulu (the published reference) plus the airport's local clock.
    static func tfrTime(_ d: Date, at coord: Coord) -> String {
        let z = "\(tfrDF.string(from: d))Z"
        if let local = LocationTime.localTime(d, lat: coord.lat, lon: coord.lon) { return "\(z) · \(local)" }
        return z
    }

    /// The FAA's human-readable per-NOTAM detail page ("6/6409" → …detail_6_6409). The full text + graphic.
    static func tfrDetailURL(_ id: String) -> URL? {
        let slug = id.replacingOccurrences(of: "/", with: "_")
        return URL(string: "https://tfr.faa.gov/tfr3/?page=detail_\(slug)")
    }

    /// Active / upcoming / expired chip for a TFR, from its effective window (single source of truth in
    /// `TFR.window(at:)` — no duplicated predicate).
    @ViewBuilder static func tfrStatusChip(_ t: TFR, now: Date = Date()) -> some View {
        let (text, color): (String, Color) = {
            switch t.window(at: now) {
            case .upcoming: return ("Upcoming", .hex(0xF5A623))
            case .expired:  return ("Expired", .hex(0x8E8E93))
            case .active:   return ("Active now", .hex(0xF71433))
            }
        }()
        Text(text.uppercased())
            .font(.dsLabelSBold)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private struct FreqRow { let label: String; let value: String }
    private func freqRows(_ freqs: [String: [Double]]) -> [FreqRow] {
        let order = ["ATIS", "AWOS", "ASOS", "CTAF", "UNIC", "CLD", "GND", "TWR", "APP", "DEP", "RDO", "GTE", "ARCA", "ATC"]
        let names = ["TWR": "Tower", "GND": "Ground", "APP": "Approach", "DEP": "Departure", "CLD": "Clearance",
                     "ATIS": "ATIS", "CTAF": "CTAF", "UNIC": "UNICOM", "RDO": "Radio", "GTE": "Gate",
                     "ARCA": "Area", "AWOS": "AWOS", "ASOS": "ASOS", "ATC": "ATC"]
        return freqs.keys
            .sorted { (order.firstIndex(of: $0) ?? 99, $0) < (order.firstIndex(of: $1) ?? 99, $1) }
            .compactMap { key in
                let vals = freqs[key]!.sorted().map { String(format: "%.3f", $0) }.joined(separator: ", ")
                return vals.isEmpty ? nil : FreqRow(label: names[key] ?? key, value: vals)
            }
    }

    private func badge(_ kind: MapObjectKind, large: Bool = false) -> some View {
        let d: CGFloat = large ? 34 : 26
        return ZStack {
            Circle().fill(kindColor(kind)).frame(width: d, height: d)
            Image(systemName: kindIcon(kind)).font(.system(size: large ? 15 : 12, weight: .bold)).foregroundStyle(.white)
        }
    }

    private func kindColor(_ kind: MapObjectKind) -> Color {
        EntityTint.color(kind, model.theme)
    }

    private func kindIcon(_ kind: MapObjectKind) -> String {
        switch kind {
        case .airport:   return "airplane"
        case .vor:       return "hexagon"
        case .fix:       return "triangle"
        case .airspace:  return "circle.dashed"
        case .traffic:   return "airplane"
        case .userPoint: return "mappin"
        case .hazard:    return "flame"
        case .tfr:       return "exclamationmark.octagon"
        case .airway:    return "point.topleft.down.to.point.bottomright.curvepath"
        case .lzRisk:    return "square.grid.3x3.square"
        case .convective: return "cloud.bolt.rain.fill"
        }
    }
}

// MARK: - Airport-diagram thumbnail

/// The airport-diagram (APD) plate rendered as a tappable thumbnail in the tapped-airport card's Info tab.
/// Tapping opens that diagram full-page in the Plates tab. Renders nothing when the field publishes no
/// APD chart; downloads on demand and rasterises off-main, so it never blocks the card from appearing.
struct AirportDiagramThumbnail: View {
    @EnvironmentObject var model: AppModel
    let ident: String
    var onOpen: (AirportProcedure) -> Void

    @State private var image: UIImage?
    @State private var phase: Phase = .loading
    private enum Phase { case loading, ready, failed }

    private var diagram: AirportProcedure? { Procedures.forAirport(ident).first { $0.code == "APD" } }

    var body: some View {
        if let apd = diagram {
            Section("Airport diagram") {
                Button { Haptics.impact(.light); onOpen(apd) } label: { thumb }
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("airport-diagram-thumb")
            }
            .task(id: ident) { await load(apd) }
        }
    }

    private var thumb: some View {
        let p = model.palette
        return Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity).frame(maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                    .overlay(alignment: .bottomTrailing) {
                        Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.dsLabelSBold)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(p.overlay, in: Capsule())
                            .padding(8)
                    }
            } else {
                HStack(spacing: 8) {
                    if phase == .loading { ProgressView() }
                    Image(systemName: phase == .failed ? "exclamationmark.triangle" : "doc.richtext")
                        .foregroundStyle(p.textDim)
                    Text(phase == .failed ? "Diagram unavailable offline" : "Loading airport diagram…")
                        .font(.dsLabel).foregroundStyle(p.textDim)
                }
                .frame(maxWidth: .infinity, minHeight: 72)
            }
        }
        .contentShape(Rectangle())
    }

    private func load(_ apd: AirportProcedure) async {
        image = nil; phase = .loading
        guard let url = await PlateStore.ensureOnDisk(apd) else { phase = .failed; return }
        let rendered = await Task.detached(priority: .userInitiated) {
            PlateImageRenderer.firstPageImage(pdfURL: url, maxDimension: 900)
        }.value
        guard !Task.isCancelled else { return }            // a newer airport was tapped
        if let rendered { image = rendered; phase = .ready } else { phase = .failed }
    }
}
