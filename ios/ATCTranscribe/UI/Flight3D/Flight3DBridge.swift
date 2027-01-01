import Foundation

/// What the map screen already works out for the chart and hands to the 3D view unchanged: the point the
/// chart draws the aircraft at, the course and speed it turns the chart by, how far the position can be
/// trusted, and the filed route. Taking them from the map, rather than reading them again here, is what
/// keeps the two pictures of the same aircraft from disagreeing.
struct Flight3DFeed: Equatable {
    var ownship: Coord?
    var courseDeg: Double?
    var speedKt: Double?
    var integrity: GPSIntegrityState
    var route: [Coord]
}

/// Everything the 3D inputs are derived from, as values the app already holds and can already compare.
///
/// The model publishes many times a second for reasons that have nothing to do with this picture (a
/// transcript line, a timer, a download). Building this key allocates nothing and maps nothing, so the
/// controller compares it first and converts the model into core values only when it differs.
///
/// ⚠️ A field the conversion reads but this key does not hold is a change the picture never sees. Add the
/// source here in the same edit that makes `Flight3DBridge.inputs` read it.
struct Flight3DSourceKey: Equatable {
    var feed: Flight3DFeed
    var readout: GPSReadout
    var agl: AGLResult
    var own: OwnAltitudes
    var aircraftCount: Int
    /// Set with every replacement of the traffic list, so it stands for the list's contents.
    var aircraftAt: Date?
    var trafficFeed: TrafficFeedState
    var stratuxLink: Bool
    var showAirspace: Bool
    var showTFRs: Bool
    var theme: AppTheme
    var thermal: Bool
    var tfrCount: Int
    var tfrAt: Date?
    var tfrUnmapped: Int
    var tail: String?
    /// The controller's cached size of the bundled airspace table; nil until it has been read once.
    var airspaceCount: Int?
}

extension AppModel {

    /// The one kill switch. False where the feature is compiled out, and for the rest of the run once the
    /// renderer has failed on this device: every entry point and the screen itself ask this and nothing else.
    var flight3DAvailable: Bool { Features.flight3D && !Flight3DController.shared.latchedOff }

    /// The one predicate for "the 3D view is on screen now". The chart underneath is mounted exactly when
    /// this is false, so only one of the two renderers ever exists. Standby shows the chart and keeps
    /// `flight3DActive`, so leaving standby returns to the 3D view.
    func flight3DShown(sceneActive: Bool) -> Bool {
        flight3DAvailable && flight3DActive && sceneActive && !showRouteMap && selectedTab == .map && !standby
    }

    /// Opens the 3D view. Refused, with the reason said, while the device is hot: the view would only be
    /// closed again a moment later.
    func requestFlight3D() {
        guard flight3DAvailable else { return }
        guard Flight3DThermalGovernor.entryAllowed(thermalSerious: thermalSerious) else {
            say(Flight3DWording.hot, tone: .warn)
            return
        }
        flight3DActive = true
    }

    /// Does nothing, and says nothing, when the 3D view is not active.
    func exitFlight3D(say text: String? = nil, tone: TransientMessage.Tone = .neutral) {
        guard flight3DActive else { return }
        flight3DActive = false
        if let text { say(text, tone: tone) }
    }
}

/// The only place where the app's values become the 3D core's values.
///
/// The core names no app type and the controller converts nothing, so every question of the form "which
/// app field does this part of the picture come from" is answered in this file. It decides nothing about
/// the drawing: each function copies, renames and changes units, and where the chart already has a rule
/// (what a traffic height is measured against, how an altitude limit is written, when a position ring is
/// shown) it calls that rule instead of restating it.
///
/// ⚠️ Do NOT mark the whole enum `@MainActor`. `terrainWindow` runs inside the detached scene build, and
/// an isolated version would silently move a read of more than twenty thousand terrain cells onto the
/// main thread. The functions that read the model are marked one by one; the rest take values only.
enum Flight3DBridge {

    /// How far the aircraft flies before the weather layers are aimed again, and how wide a box they are
    /// aimed at, while the 3D view is the one on screen (the chart that normally aims them is not mounted).
    static let weatherReaimNm = 10.0
    static let weatherSpanDeg = 2.0

    /// Seeded contacts never age: there is no feed behind them to go quiet.
    static let demoTraffic = CommandLine.arguments.contains("--demo-traffic")

    /// The bundled grid's own header values, used only when the grid failed to load (its header is then nil).
    static let fallbackGrid = (latMaxDeg: 50.0, lonMinDeg: -125.0, cellsPerDegree: 60.0)

    /// More cells than any plan asks to be read (the drawn block and its one-cell apron). A plan beyond it
    /// was not made by `Flight3DTerrainPlan.make` and is answered with no terrain rather than a long read.
    static let maxReadCells = 2 * Flight3DLimits.maxTerrainCells

    /// Below this a longitude degree is treated as this share of a latitude degree, so a box about a point
    /// near a pole stays a box.
    private static let minCosLat = 0.01

    /// Route coordinates are compared to this many parts of a degree (about 11 m) when deciding whether
    /// the scene must be built again.
    private static let signatureStepsPerDegree = 10_000.0

    /// DEBUG builds only: one made-up restriction north of the aircraft, so that a live restriction can be
    /// looked at without waiting for the FAA to publish one nearby.
    private static let demoTfr: Bool = {
        #if DEBUG
        return CommandLine.arguments.contains("--flight3d-demo-tfr")
        #else
        return false
        #endif
    }()

    // MARK: - Reading the model (main actor)

    /// Read straight off the model: no loop, no map, no string.
    @MainActor static func sourceKey(model: AppModel, feed: Flight3DFeed, airspaceCount: Int?) -> Flight3DSourceKey {
        Flight3DSourceKey(
            feed: feed, readout: model.gpsReadout, agl: model.aglResult, own: model.ownAltitudes,
            aircraftCount: model.aircraft.count, aircraftAt: model.aircraftUpdatedAt,
            trafficFeed: model.trafficFeed, stratuxLink: stratuxLink(model),
            showAirspace: model.showAirspace, showTFRs: model.showTFRs, theme: model.theme,
            thermal: model.thermalSerious, tfrCount: model.tfrs.count, tfrAt: model.tfrsUpdatedAt,
            tfrUnmapped: model.tfrStatus.unmapped.count, tail: model.selectedAircraft?.callsign,
            airspaceCount: airspaceCount)
    }

    /// One sample of everything the engine draws from.
    ///
    /// ⚠️ The pilot's own altitudes are read ONCE, here, and every contact's height is measured against that
    /// one reading in the same call that reads the aircraft's own altitude. Reading them again per contact
    /// could put two contacts of one snapshot on either side of a receiver change.
    @MainActor static func inputs(model: AppModel, feed: Flight3DFeed, airspaceCount: Int?,
                                  nowS: TimeInterval) -> Flight3DInputs {
        assert(nowS.isFinite, "the clock is a number")
        let own = model.ownAltitudes
        let contacts = model.aircraft.compactMap { contact($0, own: own, isDemo: demoTraffic) }
        let shown = layers(model: model, airspaceCount: airspaceCount)
        let now = Date(timeIntervalSinceReferenceDate: nowS.isFinite ? nowS : 0)
        assert(contacts.count <= model.aircraft.count, "a contact is drawn from a report, never invented")
        return Flight3DInputs(
            ownship: ownship(model: model, feed: feed), contacts: contacts,
            ownTail: model.selectedAircraft?.callsign, layers: shown, theme: theme(model.theme),
            thermalSlow: model.thermalSerious,
            sceneSignature: sceneSignature(model: model, feed: feed, layers: shown, airspaceCount: airspaceCount,
                                           now: now))
    }

    /// The aircraft itself. Position, course and speed are the chart's own (`feed`); altitude, age and
    /// receiver are the ones every GPS number on screen comes from.
    ///
    /// The terrain colouring is offered only on the tablet's own live altitude with a height-above-ground
    /// reading behind it: that is the one altitude that comes with an accuracy. A Stratux altitude has
    /// none, and an old or last known altitude says nothing about the ground under the aircraft now.
    @MainActor static func ownship(model: AppModel, feed: Flight3DFeed) -> Flight3DOwnshipInput {
        let r = model.gpsReadout
        let altitudeIsCurrent = r.altitudeFtMSL != nil && !r.isAltitudeOld && !r.isLastKnown
        var awareness: Flight3DAwarenessInput?
        if r.source == .device, altitudeIsCurrent, let reading = model.aglResult.reading {
            awareness = Flight3DAwarenessInput(altitudeMSLm: reading.altitudeMSLm,
                                               marginM: reading.marginFt / GPSReadout.mToFt,
                                               terrainUnderM: reading.terrainElevationM)
        }
        let missing: Flight3DAwarenessOff
        if r.source == .stratux {
            missing = .noAccuracy
        } else if !altitudeIsCurrent {
            missing = .noAltitude
        } else {
            missing = .altitudeUntrusted
        }
        let receiver: Flight3DReceiver
        switch r.source {
        case .stratux: receiver = .stratux
        case .device: receiver = .device
        case .none: receiver = .none
        }
        assert(awareness == nil || receiver == .device, "only the tablet's own altitude carries an accuracy")
        assert(awareness == nil || !r.isLastKnown, "a last known altitude colours no terrain")
        return Flight3DOwnshipInput(
            position: feed.ownship.map(coord), altitudeMSLm: r.altitudeFtMSL.map { $0 / GPSReadout.mToFt },
            altitudeIsOld: r.isAltitudeOld, trackDeg: feed.courseDeg, groundSpeedKt: feed.speedKt,
            fixAtS: r.at?.timeIntervalSinceReferenceDate, isLastKnown: r.isLastKnown,
            integrity: integrity(feed.integrity, isLastKnown: r.isLastKnown), receiver: receiver,
            awareness: awareness, awarenessMissing: missing)
    }

    /// What is switched on, and what each feed has to say for itself, in the app's own words.
    ///
    /// ⚠️ The size of the airspace table is passed in, never asked for here: asking forces the first decode
    /// of a 1.4 MB file, and this runs on the main thread. Until the controller has read it once in the
    /// background the table is taken to be present, so the picture never claims a missing table it has
    /// not looked for.
    @MainActor static func layers(model: AppModel, airspaceCount: Int?) -> Flight3DLayers {
        assert((airspaceCount ?? 0) >= 0, "a table has no negative size")
        let traffic = trafficLayer(feed: model.trafficFeed, stratuxLink: stratuxLink(model), aircraft: model.aircraft)
        assert(traffic.withoutPosition >= 0, "no more contacts have a position than there are contacts")
        return Flight3DLayers(
            trafficOn: traffic.on, airspaceOn: model.showAirspace, tfrsOn: model.showTFRs,
            airspaceTableLoaded: (airspaceCount ?? 1) > 0, tfrsWithoutShape: model.tfrStatus.unmapped.count,
            tfrFeedNote: model.tfrFeedNote(), trafficFeedNote: traffic.note,
            contactsWithoutPosition: traffic.withoutPosition)
    }

    /// Everything one scene is built from, gathered on the main thread so that the build itself touches
    /// nothing but values. Called only after the airspace table has been read once, so the table lookup
    /// here is a filter over rows already in memory.
    @MainActor static func sceneRequest(need: Flight3DSceneNeed, model: AppModel, feed: Flight3DFeed,
                                        terrain: TerrainElevation) -> Flight3DSceneRequest {
        assert(need.centre.latDeg.isFinite && need.centre.lonDeg.isFinite, "a scene is built about a real point")
        let region = box(about: need.centre, radiusNm: Flight3DLimits.airspaceRadiusNm)
        var offered: [Flight3DVolumeInput] = []
        if model.showAirspace {
            offered = NavDatabase.airspaces(intersecting: region).compactMap(volume)
        }
        if model.showTFRs {
            let live = demoTfr ? model.tfrs + [demoRestriction(north: need.centre)] : model.tfrs
            offered += liveVolumes(live, centre: need.centre, box: region, now: Date())
        }
        let route = feed.route.prefix(Flight3DLimits.maxRoutePoints).map(coord)
        assert(route.count <= Flight3DLimits.maxRoutePoints, "the route is cut to what the scene can draw")
        return Flight3DSceneRequest(
            epoch: need.epoch, plan: plan(centre: need.centre, terrain: terrain), volumes: offered, route: route,
            sceneTopM: need.sceneTopM, theme: theme(model.theme), signature: need.signature)
    }

    /// A Stratux is supplying: its link is up, or a fix from it is still fresh.
    @MainActor private static func stratuxLink(_ model: AppModel) -> Bool {
        model.stratuxStatus == .connected || model.freshStratuxGPS != nil
    }

    /// One number that changes whenever the static scene would be built differently: the theme, the three
    /// layer switches, the airspace table, each live restriction and where it stands in its time window,
    /// the route, and the demo restriction. Worked out only when the source key changed.
    @MainActor private static func sceneSignature(model: AppModel, feed: Flight3DFeed, layers: Flight3DLayers,
                                                  airspaceCount: Int?, now: Date) -> Int {
        var hasher = Hasher()
        hasher.combine(model.theme)
        hasher.combine(layers.trafficOn)
        hasher.combine(layers.airspaceOn)
        hasher.combine(layers.tfrsOn)
        hasher.combine(airspaceCount ?? -1)
        for tfr in model.tfrs {
            hasher.combine(tfr.id)
            hasher.combine(windowCode(tfr.window(at: now)))
        }
        for point in feed.route.prefix(Flight3DLimits.maxRoutePoints) {
            hasher.combine(signatureSteps(point.lat))
            hasher.combine(signatureSteps(point.lon))
        }
        hasher.combine(demoTfr)
        return hasher.finalize()
    }

    private static func windowCode(_ window: TFR.Window) -> Int {
        switch window {
        case .upcoming: return 0
        case .active: return 1
        case .expired: return 2
        }
    }

    /// A coordinate as whole signature steps. A value that is not a number counts as zero: it must not
    /// trap here, and the scene builder refuses it by its own rules.
    private static func signatureSteps(_ deg: Double) -> Int {
        guard deg.isFinite, abs(deg) <= 360 else { return 0 }
        return Int((deg * signatureStepsPerDegree).rounded())
    }

    // MARK: - Values only (no isolation)

    /// One traffic report as the core draws it; nil for a report with no position, which is counted in the
    /// layer line and never drawn.
    static func contact(_ ac: Aircraft, own: OwnAltitudes, isDemo: Bool) -> Flight3DContactInput? {
        guard let c = ac.coordinate else { return nil }
        let (v, tag) = vertical(of: ac, own: own)
        assert(tag == nil || v != .onGround, "a contact on the ground carries no height tag")
        return Flight3DContactInput(
            id: ac.hex, name: ac.label, callsign: ac.callsign, registration: ac.registration,
            position: F3Coord(latDeg: c.lat, lonDeg: c.lon), vertical: v, altitudeTag: tag, trackDeg: ac.trackDeg,
            groundSpeedKt: ac.gsKt, verticalRateFpm: ac.verticalRateFpm,
            reportAtS: ac.lastSeen.timeIntervalSinceReferenceDate, isDemo: isDemo)
    }

    /// How high a contact is RELATIVE to the pilot, by the chart's own rule, and the chart's own tag for it.
    ///
    /// ⚠️ Like with like only: a difference exists when both aircraft report an altitude against the same
    /// reference. A contact that reports an altitude the pilot's receiver cannot be compared with is
    /// `uncomparable`, never a guess, and no absolute altitude of a contact leaves this function. It does
    /// not ask whether the chart's height tags are switched on: that switch is about clutter on the chart.
    static func vertical(of ac: Aircraft, own: OwnAltitudes) -> (Flight3DTrafficVertical, String?) {
        if ac.onGround { return (.onGround, nil) }
        if let d = TrafficAltitude.differenceFt(of: ac, from: own), let h = TrafficAltitude.hundreds(d) {
            return (.relative(differenceFt: d), TrafficAltitude.tag(hundreds: h))
        }
        return (ac.altBaroFt != nil || ac.altGeomFt != nil ? .uncomparable : .unknown, nil)
    }

    /// One row of the bundled airspace table; nil for a class outside the nine the picture knows how to
    /// colour. The limits are the ones shown to the pilot on the chart (feet above ground replace the sea
    /// level figure where the FAA publishes them, and a ceiling of zero is no ceiling stated).
    static func volume(_ a: Airspace) -> Flight3DVolumeInput? {
        guard let cls = Flight3DAirspaceClass(rawValue: a.cls) else { return nil }
        let f = a.floorLimit
        let c = a.ceilingLimit
        // A bundled row classed as a restriction is a standing one: said, so that it is not read as a live NOTAM.
        let name = cls == .tfr ? a.name + " (standing)" : a.name
        return Flight3DVolumeInput(
            id: "as-\(a.id)", cls: cls, name: name, limitsText: limitsText(floor: f, ceiling: c),
            rings: a.rings.map { $0.map(coord) }, floor: limit(ft: f.ft, agl: f.agl),
            ceiling: limit(ft: c.ft, agl: c.agl), isLive: false, isUpcoming: false)
    }

    /// One live restriction as volumes: one per closed loop of each of its areas, each with its own area's
    /// limits. Nothing for a restriction whose window has closed.
    ///
    /// ⚠️ An area's above-ground flag is passed on as it is. nil means the feed did not say what the limit
    /// is measured from, and that must reach the core as unknown: "400 ft" read as sea level would put a
    /// restriction over high ground underneath the terrain.
    static func volumes(_ tfr: TFR, now: Date) -> [Flight3DVolumeInput] {
        let window = tfr.window(at: now)
        guard window != .expired else { return [] }
        var out: [Flight3DVolumeInput] = []
        var n = 0
        for area in tfr.areas {
            for loop in area.singleLoops {
                defer { n += 1 }
                guard loop.ring.count >= 3 else { continue }
                out.append(Flight3DVolumeInput(
                    id: "tfr-\(tfr.id)-\(n)", cls: .tfr, name: "TFR \(tfr.id)",
                    limitsText: limitsText(floor: (area.floorFt, area.floorAGL == true),
                                           ceiling: (area.ceilingFt, area.ceilingAGL == true)),
                    rings: [loop.ring.map(coord)], floor: limit(ft: area.floorFt, agl: area.floorAGL),
                    ceiling: limit(ft: area.ceilingFt, agl: area.ceilingAGL), isLive: true,
                    isUpcoming: window == .upcoming))
            }
        }
        assert(out.count <= n, "one volume for each loop at most")
        return out
    }

    /// An altitude limit with what it is measured from. Zero or less is the surface and 99,999 or more is
    /// unlimited, as the chart's altitude text reads them; a nil flag is an unknown reference, not sea level.
    static func limit(ft: Int?, agl: Bool?) -> Flight3DLimit {
        guard let ft else { return .missing }
        if ft <= 0 { return .surface }
        if ft >= 99_999 { return .unlimited }
        guard let agl else { return .unknownReference(ft: Double(ft)) }
        return agl ? .agl(ft: Double(ft)) : .msl(ft: Double(ft))
    }

    /// "ceiling/floor" in the chart's own altitude text, so a volume's label reads as its chart label does.
    static func limitsText(floor: (ft: Int?, agl: Bool), ceiling: (ft: Int?, agl: Bool)) -> String {
        "\(AirspaceLabelAnnotation.altText(ceiling.ft, agl: ceiling.agl))/\(AirspaceLabelAnnotation.altText(floor.ft, agl: floor.agl))"
    }

    /// The ring shown round the aircraft, on the chart's own ladder. A last known position gets no ring:
    /// the ring describes a live signal, and there is none.
    static func integrity(_ s: GPSIntegrityState, isLastKnown: Bool) -> Flight3DIntegrity {
        if isLastKnown { return .normal }
        switch s {
        case .degraded: return .caution
        case .unreliable, .suspect: return .warning
        case .unknown, .nominal: return .normal
        }
    }

    /// Whether the traffic layer is on, the feed's own sentence about itself, and how many contacts were
    /// reported without a position.
    ///
    /// The feed reports "off" in two cases where traffic is nonetheless being drawn: a Stratux supplying
    /// it while the online layer is off, and seeded demo contacts. So the layer is on when the feed is on,
    /// OR a Stratux is linked, OR there are contacts. An empty sky must stay distinguishable from a dead
    /// feed, which is why the note is the feed's own text, verbatim, and nil only where it says nothing.
    static func trafficLayer(feed: TrafficFeedState, stratuxLink: Bool, aircraft: [Aircraft])
        -> (on: Bool, note: String?, withoutPosition: Int) {
        var positioned = 0
        for ac in aircraft where ac.coordinate != nil { positioned += 1 }
        assert(positioned <= aircraft.count, "a count of some of the contacts")
        return (feed != .off || stratuxLink || !aircraft.isEmpty, feed.pillText, aircraft.count - positioned)
    }

    /// Where the terrain block is anchored. A grid that failed to load has no header; the bundled grid's
    /// own values stand in, so there is still a plan, a scene whose every cell is "no data", and a line on
    /// screen saying that there is no terrain here while airspace and traffic are still drawn.
    static func plan(centre: F3Coord, terrain: TerrainElevation) -> Flight3DTerrainPlan {
        let h = terrain.gridHeader
        return Flight3DTerrainPlan.make(centre: centre, latMaxDeg: h?.latMax ?? fallbackGrid.latMaxDeg,
                                        lonMinDeg: h?.lonMin ?? fallbackGrid.lonMinDeg,
                                        cellsPerDegree: h?.cellsPerDegree ?? fallbackGrid.cellsPerDegree)
    }

    /// The plan's block of terrain cells, read through the app's own elevation lookup at each cell's centre,
    /// so the 3D surface and every other terrain number in the app come from one reader. A cell outside the
    /// grid, or one the grid has no value for, is `noData`.
    ///
    /// ⚠️ Runs in the detached scene build, on the controller's own `TerrainElevation`. It must stay free of
    /// main-actor isolation (see the type comment).
    static func terrainWindow(plan: Flight3DTerrainPlan, terrain: TerrainElevation) -> Flight3DTerrainWindow {
        let h = terrain.gridHeader
        let latMaxDeg = h?.latMax ?? fallbackGrid.latMaxDeg
        let lonMinDeg = h?.lonMin ?? fallbackGrid.lonMinDeg
        let cellsPerDegree = h?.cellsPerDegree ?? fallbackGrid.cellsPerDegree
        let rows = max(plan.readRows, 0)
        let cols = max(plan.readCols, 0)
        let (cells, overflow) = rows.multipliedReportingOverflow(by: cols)
        let sized = !overflow && cells <= maxReadCells && cellsPerDegree > 0
        assert(sized, "a terrain plan reads a bounded block of a real lattice")
        var heights = [Int16](repeating: Flight3DTerrainWindow.noData, count: sized ? cells : 0)
        if sized && terrain.isAvailable {
            for r in 0 ..< rows {
                let lat = latMaxDeg - (Double(plan.readRowStart + r) + 0.5) / cellsPerDegree
                for c in 0 ..< cols {
                    let lon = lonMinDeg + (Double(plan.readColStart + c) + 0.5) / cellsPerDegree
                    guard let metres = terrain.elevationM(at: Coord(lat: lat, lon: lon)) else { continue }
                    heights[r * cols + c] = Int16(exactly: metres.rounded()) ?? Flight3DTerrainWindow.noData
                }
            }
        }
        assert(heights.count == (sized ? cells : 0), "one value for each cell of the block")
        return Flight3DTerrainWindow(rowStart: plan.readRowStart, colStart: plan.readColStart, rows: sized ? rows : 0,
                                     cols: sized ? cols : 0, latMaxDeg: latMaxDeg, lonMinDeg: lonMinDeg,
                                     cellsPerDegree: cellsPerDegree, heightsM: heights)
    }

    static func theme(_ t: AppTheme) -> Flight3DTheme {
        switch t {
        case .cockpit: return .cockpit
        case .day: return .day
        case .night: return .night
        }
    }

    // MARK: - Helpers

    private static func coord(_ c: Coord) -> F3Coord { F3Coord(latDeg: c.lat, lonDeg: c.lon) }

    /// The box the airspace table is asked for: `radiusNm` to each side of `centre`.
    static func box(about centre: F3Coord, radiusNm: Double) -> BBox {
        assert(radiusNm >= 0, "a radius is not negative")
        let dLat = max(radiusNm, 0) * Flight3DGeo.metersPerNm / Flight3DGeo.metersPerDegreeLat
        let dLon = dLat / max(cos(centre.latDeg * .pi / 180), minCosLat)
        return BBox(minLat: centre.latDeg - dLat, minLon: centre.lonDeg - dLon,
                    maxLat: centre.latDeg + dLat, maxLon: centre.lonDeg + dLon)
    }

    /// The live restriction loops that reach into `box`, nearest to `centre` first, at most
    /// `Flight3DLimits.maxLiveTfrVolumes` of them. The national feed holds hundreds; the scene draws the
    /// ones around the aircraft.
    static func liveVolumes(_ tfrs: [TFR], centre: F3Coord, box: BBox, now: Date) -> [Flight3DVolumeInput] {
        var found: [(distanceDeg: Double, volume: Flight3DVolumeInput)] = []
        for tfr in tfrs {
            for loop in volumes(tfr, now: now) {
                guard let ring = loop.rings.first, let d = reachDeg(of: ring, from: centre, into: box) else { continue }
                found.append((d, loop))
            }
        }
        // The id breaks a tie, so the same feed always gives the same choice.
        found.sort { ($0.distanceDeg, $0.volume.id) < ($1.distanceDeg, $1.volume.id) }
        let nearest = found.prefix(Flight3DLimits.maxLiveTfrVolumes).map(\.volume)
        assert(nearest.count <= Flight3DLimits.maxLiveTfrVolumes, "at most the cap is offered to the scene")
        return nearest
    }

    /// How far `centre` is from the ring's bounding box, in degrees of latitude (zero inside it); nil when
    /// that box does not meet `box` at all, or the ring holds a point that is not a coordinate.
    private static func reachDeg(of ring: [F3Coord], from centre: F3Coord, into box: BBox) -> Double? {
        guard let first = ring.first else { return nil }
        var minLat = first.latDeg, maxLat = first.latDeg, minLon = first.lonDeg, maxLon = first.lonDeg
        for point in ring {
            guard point.latDeg.isFinite, point.lonDeg.isFinite else { return nil }
            minLat = min(minLat, point.latDeg)
            maxLat = max(maxLat, point.latDeg)
            minLon = min(minLon, point.lonDeg)
            maxLon = max(maxLon, point.lonDeg)
        }
        let bounds = BBox(minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon)
        guard bounds.intersects(box) else { return nil }
        let dLat = max(minLat - centre.latDeg, centre.latDeg - maxLat, 0)
        let dLon = max(minLon - centre.lonDeg, centre.lonDeg - maxLon, 0)
        let distanceDeg = hypot(dLat, dLon * max(cos(centre.latDeg * .pi / 180), minCosLat))
        assert(distanceDeg >= 0, "a distance is not negative")
        return distanceDeg
    }

    /// The made-up restriction of the DEBUG seam: a square of 5 NM half-size centred 8 NM north of
    /// `centre`, from the surface to 5,000 ft above sea level, in effect now. It goes through `volumes`
    /// like any restriction from the feed, so what is looked at is the live path.
    private static func demoRestriction(north centre: F3Coord) -> TFR {
        let middle = Flight3DGeo.destination(from: centre, bearingDeg: 0, distanceNm: 8)
        let half = box(about: middle, radiusNm: 5)
        let ring = [Coord(lat: half.minLat, lon: half.minLon), Coord(lat: half.minLat, lon: half.maxLon),
                    Coord(lat: half.maxLat, lon: half.maxLon), Coord(lat: half.maxLat, lon: half.minLon),
                    Coord(lat: half.minLat, lon: half.minLon)]
        let area = TFRArea(ring: ring, floorFt: 0, ceilingFt: 5_000, floorAGL: false, ceilingAGL: false)
        return TFR(id: "0/0001", type: .special, title: "Demonstration restriction", areas: [area], floorFt: 0,
                   ceilingFt: 5_000, floorAGL: false, ceilingAGL: false)
    }
}
