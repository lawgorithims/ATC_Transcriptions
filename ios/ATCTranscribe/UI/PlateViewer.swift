import SwiftUI
import PDFKit

/// One marker (ownship or a traffic target) to draw on a georeferenced plate.
struct PlateTraffic { let coord: Coord; let track: Double? }

/// A PDF annotation that draws an ownship dot or a traffic chevron in PAGE space, so PDFKit pans/zooms
/// it with the plate for free. Ownship = blue dot; traffic = orange chevron rotated to its track.
/// How far to believe the airplane on the plate.
enum PlateOwnshipMark: Equatable {
    case good
    case poor(radiusM: Double, isRed: Bool)      // in a circle as wide as the fix is uncertain
    case doubtful(isRed: Bool)      // the fix claims to be good and disagrees with the path. Its own figure is not
                                    // repeated: "±5 m" beside a place two miles off says the opposite of the truth.
    case old                        // the fixes stopped: a grey outline where the last one was

    /// For a fix that is not good, in the colour the map gives it.
    static func of(_ a: GPSIntegrityAssessment) -> PlateOwnshipMark {
        let isRed = a.state >= .unreliable
        guard let m = a.horizontalAccuracyM, m > GPSIntegrityMonitor.Config().degradedAccuracyM,
              a.state != .suspect, a.displacedM == nil else { return .doubtful(isRed: isRed) }
        return .poor(radiusM: m, isRed: isRed)
    }
}

final class PlateMarkerAnnotation: PDFAnnotation {
    enum Kind { case ownship, traffic }
    private let kind: Kind
    private let headingDeg: Double?
    private let mark: PlateOwnshipMark
    private let ringPt: CGFloat

    /// `ringPt`: the accuracy circle's radius on the page, 0 for none.
    init(pagePoint: CGPoint, kind: Kind, heading: Double?, mark: PlateOwnshipMark = .good, ringPt: CGFloat = 0) {
        self.kind = kind; self.headingDeg = heading; self.mark = mark; self.ringPt = ringPt
        let r: CGFloat = max(13, ringPt + 2)
        super.init(bounds: CGRect(x: pagePoint.x - r, y: pagePoint.y - r, width: 2 * r, height: 2 * r),
                   forType: .stamp, withProperties: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let r: CGFloat = 26 * 0.42
        context.saveGState()
        switch kind {
        case .ownship:
            drawOwnship(at: c, r: r, in: context)
        case .traffic:
            context.translateBy(x: c.x, y: c.y)
            // Page space is y-up (north = +y). Heading is clockwise-from-north → rotate by -heading.
            if let h = headingDeg { context.rotate(by: -CGFloat(h) * .pi / 180) }
            let s = r
            context.beginPath()
            context.move(to: CGPoint(x: 0, y: s))               // nose (north at 0°)
            context.addLine(to: CGPoint(x: -s * 0.72, y: -s))
            context.addLine(to: CGPoint(x: 0, y: -s * 0.45))
            context.addLine(to: CGPoint(x: s * 0.72, y: -s))
            context.closePath()
            context.setFillColor(UIColor.systemOrange.cgColor)
            context.setStrokeColor(UIColor.black.withAlphaComponent(0.6).cgColor)
            context.setLineWidth(0.8)
            context.drawPath(using: .fillStroke)
        }
        context.restoreGState()
    }

    private func drawOwnship(at c: CGPoint, r: CGFloat, in context: CGContext) {
        let dot = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        if mark == .old {
            context.setLineWidth(4.5); context.setStrokeColor(UIColor.white.cgColor)
            context.strokeEllipse(in: dot)
            context.setLineWidth(2.2); context.setStrokeColor(UIColor.darkGray.cgColor)
            context.strokeEllipse(in: dot)
            return
        }
        let color: UIColor
        switch mark {
        case .poor(_, let isRed), .doubtful(let isRed): color = isRed ? .systemRed : .systemOrange
        case .good, .old: color = .systemBlue
        }
        if ringPt > r {
            let ring = CGRect(x: c.x - ringPt, y: c.y - ringPt, width: 2 * ringPt, height: 2 * ringPt)
            context.setFillColor(color.withAlphaComponent(0.12).cgColor); context.fillEllipse(in: ring)
            context.setStrokeColor(color.cgColor); context.setLineWidth(1.2); context.strokeEllipse(in: ring)
        }
        context.setFillColor(color.cgColor)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(1.6)
        context.addEllipse(in: dot)
        context.drawPath(using: .fillStroke)
    }
}

/// Renders a PDF (an FAA terminal-procedure plate) with PDFKit — pinch-zoom, scroll, native. When a
/// georeference is supplied and `showTraffic` is on, plots ownship + ADS-B traffic on the page.
struct PDFKitView: UIViewRepresentable {
    let url: URL
    var georef: PlateGeorefEntry? = nil
    var ownship: Coord? = nil
    var ownshipMark: PlateOwnshipMark = .good
    var traffic: [PlateTraffic] = []
    var showTraffic: Bool = false

    func makeCoordinator() -> State { State() }
    final class State: NSObject {
        var loadedURL: URL?; var signature = ""; var markers: [PDFAnnotation] = []

        func watchZoom(_ v: PDFView) {
            NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged(_:)),
                                                   name: .PDFViewScaleChanged, object: v)
        }

        /// PDFKit stops at 5x while it fits the page itself. Once the pilot has zoomed, let it go to 8x.
        @MainActor @objc private func scaleChanged(_ note: Notification) {
            guard let v = note.object as? PDFView, !v.autoScales, v.maxScaleFactor < 8 else { return }
            v.minScaleFactor = 0.2
            v.maxScaleFactor = 8
        }
    }

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.backgroundColor = .black
        context.coordinator.watchZoom(v)
        Self.show(PDFDocument(url: url), in: v)
        context.coordinator.loadedURL = url
        applyMarkers(v, context.coordinator)
        return v
    }

    /// Put `document` on screen fitted to the view's width, free to pinch from there.
    ///
    /// No zoom limits here: setting either one turns `autoScales` off, and the plate then opened at a
    /// fixed size. `autoScales` is set again for every document, because a pinch also turns it off and the
    /// next chart would keep that scale.
    static func show(_ document: PDFDocument?, in v: PDFView) {
        v.document = document
        v.autoScales = true
    }

    func updateUIView(_ v: PDFView, context: Context) {
        if context.coordinator.loadedURL != url {
            Self.show(PDFDocument(url: url), in: v)
            context.coordinator.loadedURL = url
            context.coordinator.signature = ""; context.coordinator.markers = []
        }
        applyMarkers(v, context.coordinator)
    }

    /// Rebuild the ownship/traffic annotations only when they actually moved (signature guard) — the
    /// live-traffic feed re-evaluates the SwiftUI view a few times a second and we don't want to churn
    /// the PDF each time.
    private func applyMarkers(_ v: PDFView, _ co: State) {
        guard let page = v.document?.page(at: 0) else { return }
        let active = showTraffic && georef != nil
        let sig = signature(active: active)
        if sig == co.signature { return }
        co.signature = sig
        for a in co.markers { page.removeAnnotation(a) }
        co.markers = []
        guard active, let g = georef else { return }
        let size = page.bounds(for: .mediaBox).size
        if let own = ownship, let pt = g.pagePoint(lat: own.lat, lon: own.lon, pageSize: size) {
            var ring: CGFloat = 0
            if case .poor(let m, _) = ownshipMark, m.isFinite, g.widthMeters > 0 {
                ring = min(CGFloat(max(m, 0) / g.widthMeters) * size.width, size.width)
            }
            let a = PlateMarkerAnnotation(pagePoint: pt, kind: .ownship, heading: nil, mark: ownshipMark, ringPt: ring)
            page.addAnnotation(a); co.markers.append(a)
        }
        var drawn = 0
        for t in traffic where drawn < 200 {                    // bounded
            guard let pt = g.pagePoint(lat: t.coord.lat, lon: t.coord.lon, pageSize: size) else { continue }
            let a = PlateMarkerAnnotation(pagePoint: pt, kind: .traffic, heading: t.track)
            page.addAnnotation(a); co.markers.append(a); drawn += 1
        }
    }

    private func signature(active: Bool) -> String {
        guard active else { return "off" }
        func r(_ d: Double) -> Int { Int((d * 5000).rounded()) }   // ~0.0002° buckets
        var s = "on|"
        if let o = ownship { s += "\(r(o.lat)),\(r(o.lon)),\(ownshipMark)" }
        s += "|"
        for t in traffic.prefix(200) { s += "\(r(t.coord.lat)),\(r(t.coord.lon));" }
        return s
    }
}

/// Full-screen viewer for one approach/departure/arrival plate. Loads from the offline `PlateStore`
/// cache, downloading once if needed (with a spinner) and degrading to an offline notice if it isn't
/// cached and there's no signal. `onSendToMap` (when provided) offers the "overlay on the map" action.
/// For a georeferenced plate it can also plot the ownship position + ADS-B traffic on the chart.
struct PlateViewer: View {
    let procedure: AirportProcedure
    let airport: String
    let palette: Palette
    @ObservedObject var deviceLocation: DeviceLocation      // observed directly (nested-observable, see C2)
    /// Observed directly for the same reason: a change inside `AppModel.minima` does not redraw a view
    /// that only observes `AppModel`, so the Minima button would never appear once the parse finished.
    @ObservedObject var minimaStore: MinimaStore
    /// Given the chart ON SCREEN and its page. The chart is passed, not left to the caller: after a flip
    /// it is no longer the one the viewer was opened with, and the placement on the map follows the chart.
    var onSendToMap: ((AirportProcedure, URL) -> Void)? = nil
    var onClose: () -> Void

    @EnvironmentObject var model: AppModel
    @EnvironmentObject var metars: MetarStore
    @State private var url: URL?
    @State private var loading = true
    @State private var showOverlay = true                  // show ownship/traffic by default on a georef'd plate
    @State private var showMinima = false
    @State private var showCannotPlace = false
    /// The plate FLIPPED to, or nil while the injected one is showing. See `flipPartner`.
    @State private var flipped: AirportProcedure?
    /// ITEM 11, finally paying off: showing the VECTOR chart instead of the raster page.
    ///
    /// This is the flip-flop the feature list actually describes — "instantly revert to the classic
    /// raster chart" only means something once there is a vector chart to revert FROM. The raster page
    /// stays loaded underneath, so the swap is a view change and not a reload.
    @State private var showingVector = false

    /// THE plate on screen. Every read below goes through this and never through `procedure` directly —
    /// title, georef, minima, and the document URL must describe the same chart at all times. Mixing
    /// them would draw one plate's page under another's name with a third's georeference feeding the
    /// ownship transform, which is the single most dangerous thing this screen can do.
    private var current: AirportProcedure { flipped ?? procedure }

    /// The chart to flip to: the airport DIAGRAM, resolved here rather than injected so both presenters
    /// (`PlatesTabView` and `MapObjectView`) get the control without either having to pass it.
    ///
    /// Usually absent. Measured against the bundled cycle, 2,291 of 3,197 charted airports publish no
    /// APD at all — so a missing partner is the MAJORITY case and the control is HIDDEN rather than
    /// disabled, following the by-minima button next door.
    private var flipPartner: AirportProcedure? {
        let diagram = Procedures.forAirport(airport).first { $0.code == "APD" }
        guard let diagram, diagram.id != procedure.id else { return nil }
        return diagram
    }

    private var georef: PlateGeorefEntry? { PlateGeoref.lookup(pdf: current.pdf) }

    /// Charts drawn to scale, where a missing map position is worth explaining rather than hiding.
    static func expectsMapPosition(_ p: AirportProcedure) -> Bool { p.code == "APD" || p.category == .approach }

    /// The vector chart for the plate on screen, when its geometry is coded.
    ///
    /// Built from CIFP for an APPROACH, and from the runway thresholds for an airport DIAGRAM. nil for
    /// anything else — a minimums booklet or a hot-spot chart has no geometry, and offering a blank
    /// vector view for one would be worse than the page itself.
    private var vectorChart: VectorProcedureChart? {
        switch current.category {
        case .airport:
            let rwys = CIFP.runways(airport: airport)
            guard !rwys.isEmpty else { return nil }
            let d = VectorProcedureChart.airportDiagram(airport: airport, runways: rwys)
            return d.primitives.isEmpty ? nil : d
        case .approach:
            // Match the plate to its coded procedure through the app's own scorer, so the chart drawn
            // is the procedure this page is about.
            let candidates = CIFP.approaches(airport: airport)
                .map { (ident: $0.ident, name: $0.name, runway: $0.runway) }
            guard let m = ApproachActivation.matchPlate(plateName: current.name, runway: nil,
                                                        candidates: candidates).first,
                  let proper = CIFP.approachProper(airport: airport, ident: m.ident) else { return nil }
            // ⚠️ THE FLOWN APPROACH ONLY. The raw approach-proper row is 47.4% MISSED-APPROACH legs, and
            // drawing them in the same weight and colour showed one continuous magenta line through the
            // field and out the other side — the exact failure ProcedureRoute.approachLegs was written
            // to fix on the map ("the missed-approach hold appeared as a normal enroute leg of an
            // approach nobody had gone missed on"). It also framed the chart to a shape a median 2.59x
            // wider than the approach, so the part being flown was squeezed into a corner.
            let all = Array(CIFP.legs(procedureID: proper.id).prefix(256))
            let split = ApproachActivation.splitMissed(
                all.map { (seq: $0.seq, fix: $0.fix, legType: $0.legType) }, roles: all.map(\.role))
            let missed = Set(split.missed)
            let legs = all.filter { !missed.contains($0.seq) }
            // The runway, from its own thresholds, so the chart has the thing the approach ends at.
            let rwys = CIFP.runways(airport: airport)
            var thresholds: (from: Coord, to: Coord, designator: String)?
            if !m.runway.isEmpty,
               let end = rwys.first(where: { $0.designator.uppercased() == "RW" + m.runway.uppercased() }),
               let opp = VectorProcedureChart.reciprocal(of: m.runway),
               let far = rwys.first(where: {
                   $0.designator.uppercased().replacingOccurrences(of: "RW", with: "") == opp }),
               Geo.nmBetween(end.coord, far.coord) < 5 {
                thresholds = (from: end.coord, to: far.coord, designator: m.runway)
            }
            let chart = VectorProcedureChart.build(legs: legs, airport: airport,
                                                   procedureName: m.name, kind: "IAP",
                                                   runwayThresholds: thresholds)
            return chart.extent.count >= 2 ? chart : nil
        case .departure, .arrival:
            // ⚠️ THIS CASE WAS `default: return nil`, so the SID/STAR framing had no way to be reached
            // from the app at all — the terminal-end fit was written, tested and unreachable.
            let want = current.category == .departure ? "SID" : "STAR"
            return terminalChart(kind: want)
        default:
            return nil
        }
    }

    /// A departure or arrival drawn from its coded legs.
    ///
    /// ⚠️ I WROTE THIS AS A SUBSTRING MATCH AND IT MATCHED NOTHING. The chart is titled "LUCIT THREE
    /// (RNAV)" and CIFP idents it `LUCIT3`, so `plate.contains(ident)` was true for 0 of the 6,015
    /// bundled terminal charts that have a coded procedure — the Vector button is gated on
    /// `vectorChart != nil`, so it simply never appeared and the bug looked like missing geometry.
    /// `TerminalChartMatch` carries the measurement and the rule.
    ///
    /// ⚠️ AND ONE ROW IS NOT THE PROCEDURE. A SID is coded as a runway transition + a common segment +
    /// an enroute transition, and a single row is a mean 17.5% of its legs — drawing one row draws a
    /// fragment and calls it the departure. `ProcedureRoute.sidLegs`/`starLegs` assemble the whole
    /// thing, deduping shared fixes, which is the same path the moving map draws, so the chart and the
    /// magenta line cannot disagree.
    private func terminalChart(kind: String) -> VectorProcedureChart? {
        let rows = CIFP.procedures(airport: airport).prefix(2048).filter { $0.kind == kind }
        guard let ident = TerminalChartMatch.match(plateName: current.name,
                                                   idents: rows.map(\.ident)),
              let row = rows.first(where: { $0.ident.uppercased() == ident })
        else { return nil }
        let loaded = LoadedProcedure(airport: airport, kind: kind, ident: row.ident,
                                     name: row.name.isEmpty ? row.ident : row.name,
                                     runway: row.runway, transition: row.transition, fixes: [])
        let legs = kind == "SID"
            ? ProcedureRoute.sidLegs(loaded, connectingFix: nil, departureRunway: nil)
            : ProcedureRoute.starLegs(loaded, connectingFix: nil, landingRunway: nil)
        guard legs.count >= 2 else { return nil }
        let chart = VectorProcedureChart.build(legs: Array(legs.prefix(512)), airport: airport,
                                               procedureName: row.name.isEmpty ? row.ident : row.name,
                                               kind: kind, runwayThresholds: nil)
        return chart.extent.count >= 2 ? chart : nil
    }
    private var trafficMarkers: [PlateTraffic] {
        model.aircraft.compactMap { ac in ac.coordinate.map { PlateTraffic(coord: $0, track: ac.trackDeg) } }
    }
    /// Ownship: the same point the map draws, in every GPS state.
    ///
    /// ⚠️ IT USED TO COME OFF THE PLATE WHEN THE FIX WAS POOR, so the airplane vanished in the middle of an
    /// approach. It stays now, and `ownshipMark` says how far to believe it: amber with a circle of its own
    /// uncertainty when poor, a grey outline with its age when GPS has stopped.
    private var ownshipCoord: Coord? { model.presentPosition }

    private var ownshipMark: PlateOwnshipMark {
        if model.presentPositionIsOld { return .old }
        if model.stratuxOwnshipTrusted || model.gpsIntegrity.isTrustedForGuidance { return .good }
        return .of(model.gpsIntegrity)
    }

    /// The page with its markers. On a clock because a Stratux fix goes stale by age alone: a dropped
    /// link publishes nothing, and nothing else would mark the airplane on the plate as old.
    private func platePage(_ url: URL) -> some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            PDFKitView(url: url, georef: georef,
                       ownship: showOverlay ? ownshipCoord : nil, ownshipMark: ownshipMark,
                       traffic: showOverlay ? trafficMarkers : [],
                       showTraffic: showOverlay)
                .ignoresSafeArea(edges: .bottom)
                // Night: a non-interactive dark + red scrim tames the white-page blast while
                // keeping PDFKit's vector zoom (true inversion of a live PDFView isn't cheap).
                .overlay {
                    if model.theme == .night {
                        ZStack {
                            Color.black.opacity(0.35)
                            Color.hex(0xFF2E14).opacity(0.08)
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) { if showOverlay { trafficLegend } }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if showingVector, let chart = vectorChart {
                    // The FIELD is what makes a SID or STAR readable: fitting one to its whole extent
                    // gives a ~200 NM chart (STAR median 96.1 NM to its furthest leg, p90 200.6) on
                    // which the terminal end — the part actually flown — is a dot. Passing it lets the
                    // view open on `.terminal`; an approach ignores it and frames whole.
                    VectorProcedureView(chart: chart, palette: palette,
                                        theme: MapTheme.forLayer(model.chartLayer, theme: model.theme),
                                        field: ProcedureRoute.fieldPosition(airport))
                        .ignoresSafeArea(edges: .bottom)
                } else if let url {
                    platePage(url)
                } else if loading {
                    ProgressView("Downloading plate…").tint(palette.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    offlineState
                }
            }
            // This page covers the tab bar, and the warnings above it.
            .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings() }
            // COLD TEMPERATURE RESTRICTED AIRPORT. An advisory above the plate when the reported
            // temperature is at or below the snowflake figure — never a gate; the plate stays usable.
            .safeAreaInset(edge: .top, spacing: 0) {
                if current.category == .approach {
                    ColdTemperatureBannerHost(procedure: current, airport: airport, palette: palette,
                                              plateReady: url != nil, store: model.coldTemperature)
                }
            }
            .navigationTitle(current.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onClose() }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(current.name).font(.dsHeadline).lineLimit(1)
                        Text(airport).font(.dsLabelS).foregroundStyle(palette.textDim)
                    }
                }
                // Ownship + traffic overlay — only possible on a georeferenced plate (needs world→page).
                // Airport diagrams are georeferenced as of Tools/build_apd_georef.py, so this is where
                // the surface-awareness picture comes from: own position and ADS-B traffic on the taxi
                // chart. Before that table existed every diagram was a georef miss and this toggle
                // simply never appeared.
                if url != nil, georef != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Haptics.impact(.light); showOverlay.toggle()
                        } label: {
                            Label("My Position", systemImage: showOverlay ? "location.fill" : "location")
                        }
                        .tint(showOverlay ? palette.accent : palette.textDim)
                        .accessibilityIdentifier("plate-traffic-toggle")
                    }
                }
                // The minima block, read off this plate. Offered only once the plate is on disk and the
                // parse actually produced a table — a button that opens an empty panel is worse than no
                // button, because it implies the numbers were checked and found absent.
                if url != nil, minimaStore.result(for: current)?.minima != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button { Haptics.impact(.light); showMinima = true } label: {
                            Label("Minima", systemImage: "arrow.down.to.line")
                        }
                        .accessibilityIdentifier("plate-minima")
                    }
                }
                // VECTOR ⇄ RASTER. Offered only when the coded geometry exists — an empty vector chart
                // would be a worse answer than the plate the pilot already has.
                if vectorChart != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Haptics.impact(.light); showingVector.toggle()
                        } label: {
                            Label(showingVector ? "Chart" : "Vector",
                                  systemImage: showingVector ? "doc.richtext" : "scribble.variable")
                        }
                        .tint(showingVector ? palette.accent : palette.textDim)
                        .accessibilityIdentifier("plate-vector-toggle")
                    }
                }
                if let partner = flipPartner {
                    ToolbarItem(placement: .primaryAction) { flipButton(partner) }
                }
                // Overlay-on-map is georef-only (the placement is not manually adjustable), so the
                // action is hidden for schematic plates (SIDs/STARs/minimums) with no georeference. An
                // approach plate or airport diagram usually has one, so for those the button stays and says why.
                // Airport diagrams reach this now that the table carries them — which is the whole
                // point: the surface chart is the one a pilot reads while the aircraft is moving.
                if let onSendToMap, let url, georef != nil || Self.expectsMapPosition(current) {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            if georef != nil { onSendToMap(current, url) } else { showCannotPlace = true }
                        } label: { Label("Overlay on map", systemImage: "map") }
                            .tint(georef != nil ? palette.accent : palette.textDim)
                            .accessibilityIdentifier("plate-overlay-map")
                    }
                }
            }
            .alert("Cannot overlay this chart", isPresented: $showCannotPlace) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("There is no map position for \(current.name), so it cannot be placed on the map.")
            }
        }
        .tint(palette.accent)
        // `.task(id:)`, NOT a bare `.task`. A plain task runs once per view identity, so flipping the
        // internal state would have changed the title, the georef and the minima lookup while `url` still
        // pointed at the OUTGOING document — plate A's page under plate B's name, with plate B's
        // transform placing ownship on it.
        .task(id: current.id) { await load() }
        .onChange(of: url) { _, new in
            guard new != nil else { return }
            minimaStore.ensure(current, airport: airport)
        }
        .sheet(isPresented: $showMinima) {
            if let parsed = minimaStore.result(for: current), let m = parsed.minima {
                NavigationStack {
                    MinimaPanel(minima: m, refusals: parsed.refusals,
                                temperatureC: metars.metar(airport)?.currentTempC(), palette: palette)
                        .navigationTitle("Minima")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showMinima = false }
                            }
                        }
                }
                .showsEngineBanner().environmentObject(model)
                .tint(palette.accent)
                .presentationDetents([.large, .medium])
            }
        }
        // Run the device GPS only while a GEOREFERENCED plate is open (it's the only kind that can plot
        // ownship); stop on close so it isn't a background battery drain. The stop is SYMMETRIC with the
        // GPS is owned by the always-mounted map (single owner) — the plate viewer only READS
        // deviceLocation.coord to place ownship, so it no longer starts/stops the shared session
        // (which previously left the map's ownship frozen after the viewer closed).
    }

    /// Swap between the approach plate and the airport diagram in one tap.
    ///
    /// This is the alternation this app leaves most expensive. Everything else is already cheap to swap
    /// — tabs stay mounted, every chart base stays tile-loaded — but only one plate exists at a time,
    /// and 0 of 908 airport diagrams are georeferenced, so the two cannot both be put on the map
    /// instead. Going approach → diagram → approach otherwise costs Done, scroll the binder, find the
    /// APD, tap, at the busiest minute of the flight.
    @ViewBuilder private func flipButton(_ partner: AirportProcedure) -> some View {
        let showingPartner = (flipped != nil)
        Button {
            Haptics.impact(.light)
            // Reset the document state AT the swap so the spinner and the offline notice keep telling
            // the truth while the new plate loads, rather than the old page lingering under a new title.
            url = nil
            loading = true
            flipped = showingPartner ? nil : partner
        } label: {
            Label(showingPartner ? procedure.name : partner.name,
                  systemImage: "arrow.left.arrow.right.square")
        }
        .tint(showingPartner ? palette.accent : palette.textDim)
        .accessibilityIdentifier("plate-flip")
    }

    /// A small caption under the chart when the overlay is on — states what the markers are and the
    /// honest caveat (georef is a reference aid; own position needs a Stratux/GPS fix).
    private var trafficLegend: some View {
        HStack(spacing: 12) {
            switch ownshipMark {
            case .good: Label("You", systemImage: "circle.fill").foregroundStyle(.blue)
            case .doubtful(let isRed):
                Label("You, GPS doubtful", systemImage: "circle.fill").foregroundStyle(isRed ? .red : .orange)
            case .poor(let m, let isRed):
                Label("You, GPS poor ±\(Int(min(max(m, 0), 1e6).rounded())) m", systemImage: "circle.fill")
                    .foregroundStyle(isRed ? .red : .orange)
            case .old:
                Label("Last GPS \(model.gpsLastKnownAge ?? "") ago", systemImage: "circle").foregroundStyle(palette.text)
            }
            Label("Traffic", systemImage: "triangle.fill").foregroundStyle(.orange)
            if ownshipCoord == nil { Text("· waiting for GPS").foregroundStyle(palette.textDim) }
        }
        .font(.dsLabelS).padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.overlay, in: Capsule())
        .padding(.bottom, 10)
    }

    private var offlineState: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.slash").font(.system(size: 34)).foregroundStyle(palette.textDim)
            Text("Plate not downloaded").font(.dsHeadline).foregroundStyle(palette.text)
            Text("This plate isn’t cached yet and couldn’t be fetched. Connect to the internet once to download it, then it works offline.")
                .font(.dsLabel).foregroundStyle(palette.textDim)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            Button("Try again") { Haptics.impact(.light); Task { loading = true; await load() } }
                .buttonStyle(.borderedProminent).tint(palette.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load() async {
        let want = current
        // Instant path: already cached.
        if let cached = PlateStore.localURL(want), FileManager.default.fileExists(atPath: cached.path) {
            url = cached; loading = false; return
        }
        let got = await PlateStore.ensureOnDisk(want)
        // A slow fetch can land after the pilot has flipped again; adopting it would put the wrong
        // document on screen. `.task(id:)` cancels the old task, but the await may already have resumed.
        guard want.id == current.id else { return }
        url = got
        loading = false
    }
}
