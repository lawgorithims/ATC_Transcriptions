#if canImport(UIKit)
import CoreLocation
import UIKit
import XCTest
@testable import ATCTranscribe

/// The one place where the app's values become the 3D core's values, checked against the app itself.
///
/// The core's own tests cannot do this: they compile without the app and work from copies of its rules
/// (`Flight3DTestSupport`). These tests are what keeps the copies honest. Each one puts the same value
/// through the bridge and through the app's own code (the elevation lookup, the airspace table, the
/// chart's altitude text and colour tables, the traffic height rule, the 2D map's position smoother) and
/// asks that the two agree.
///
/// Mac-only: the file compiles to nothing where the app itself does not compile.
@MainActor
final class Flight3DBridgeTests: XCTestCase {

    private typealias Support = Flight3DTestSupport

    override func setUp() {
        super.setUp()
        Flight3DController.shared.resetForTesting()  // a test of the controller may have left the feature latched off
        AppModel.hazardCacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flight3d-bridge-\(UUID().uuidString)")
    }

    override func tearDown() {
        AppModel.hazardCacheDirectory = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    /// A model whose live feeds stay paused, so a test never starts a download.
    private func quietModel() -> AppModel {
        let m = AppModel()
        m.thermalSerious = true
        return m
    }

    /// Twenty seconds north at 116 kt on the tablet's own receiver, every fix a good one. The clock is
    /// left where the trace ended, so the last fix is current.
    private func flyingModel(from start: Coord, altitudeM: Double) -> AppModel {
        let m = quietModel()
        let t0 = Date()
        for s in 0...20 {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            GPSAlertTraceTests.deliver(GPSAlertTraceTests.Reading(north: Double(s) * 60, altitude: altitudeM),
                                       at: now, to: m, from: start)
        }
        return m
    }

    private func feed(_ m: AppModel, courseDeg: Double? = 0, speedKt: Double? = 116) -> Flight3DFeed {
        Flight3DFeed(ownship: m.presentPosition, courseDeg: courseDeg, speedKt: speedKt, integrity: .nominal, route: [])
    }

    private func aircraft(hex: String = "a1b2c3", lat: Double? = 40.1, lon: Double? = -100.2, baroFt: Int? = nil,
                          geomFt: Int? = nil, onGround: Bool = false) -> Aircraft {
        Aircraft(hex: hex, lat: lat, lon: lon, altBaroFt: baroFt, altGeomFt: geomFt, onGround: onGround,
                 fetchedAt: Date(timeIntervalSinceReferenceDate: 800_000_000), seenSec: 2)
    }

    /// A closed square of `halfDeg` about `centre`.
    private func square(about centre: Coord, halfDeg: Double = 0.1) -> [Coord] {
        [Coord(lat: centre.lat - halfDeg, lon: centre.lon - halfDeg), Coord(lat: centre.lat - halfDeg, lon: centre.lon + halfDeg),
         Coord(lat: centre.lat + halfDeg, lon: centre.lon + halfDeg), Coord(lat: centre.lat + halfDeg, lon: centre.lon - halfDeg),
         Coord(lat: centre.lat - halfDeg, lon: centre.lon - halfDeg)]
    }

    private func restriction(id: String = "6/5198", areas: [TFRArea], effective: Date? = nil, expires: Date? = nil,
                             floorAGL: Bool? = nil, ceilingAGL: Bool? = nil) -> TFR {
        TFR(id: id, type: .security, title: "Test restriction", areas: areas, floorFt: 0, ceilingFt: 3_000,
            effective: effective, expires: expires, floorAGL: floorAGL, ceilingAGL: ceilingAGL)
    }

    /// A made-up terrain grid of two degrees by two at one arc-minute, written in the app's own file format.
    private enum Grid {
        static let name = "flight3d_test_grid"
        static let latMaxDeg = 41.0
        static let latMinDeg = 39.0
        static let lonMinDeg = -101.0
        static let lonMaxDeg = -99.0
        static let cellsPerDegree = 60.0
        static let rows = 120
        static let cols = 120
        static let noData: Int16 = -32_768

        /// Different in every row and column, below sea level in places, and with holes.
        static func value(row: Int, col: Int) -> Int16 {
            if (row + col) % 17 == 0 { return noData }
            return Int16((row * 37 + col * 11) % 4_000 - 200)
        }
    }

    private func writeGrid() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flight3d-grid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let header: [String: Any] = [
            "version": 1, "latMax": Grid.latMaxDeg, "latMin": Grid.latMinDeg, "lonMin": Grid.lonMinDeg,
            "lonMax": Grid.lonMaxDeg, "rows": Grid.rows, "cols": Grid.cols, "cellsPerDegree": Grid.cellsPerDegree,
            "noData": Int(Grid.noData), "units": "metres", "aggregation": "max",
        ]
        try JSONSerialization.data(withJSONObject: header).write(to: dir.appendingPathComponent(Grid.name + ".json"))
        var bytes = Data()
        bytes.reserveCapacity(Grid.rows * Grid.cols * 2)
        for row in 0 ..< Grid.rows {
            for col in 0 ..< Grid.cols {
                let raw = UInt16(bitPattern: Grid.value(row: row, col: col))   // little-endian, as the format says
                bytes.append(UInt8(raw & 0xFF))
                bytes.append(UInt8(raw >> 8))
            }
        }
        try bytes.write(to: dir.appendingPathComponent(Grid.name + ".bin"))
        return dir
    }

    private func components(_ color: UIColor) -> (r: Double, g: Double, b: Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a), "the chart's colour is not an RGB colour")
        return (Double(r), Double(g), Double(b))
    }

    private func assertSameColour(_ core: Flight3DColor, _ app: UIColor, _ what: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let c = components(app)
        let step = 1.0 / 255.0 + 1e-6
        XCTAssertEqual(Double(core.r), c.r, accuracy: step, "\(what): red", file: file, line: line)
        XCTAssertEqual(Double(core.g), c.g, accuracy: step, "\(what): green", file: file, line: line)
        XCTAssertEqual(Double(core.b), c.b, accuracy: step, "\(what): blue", file: file, line: line)
    }

    // MARK: - Terrain

    func testTerrainWindowEqualsElevationLookupPerCell() throws {
        let terrain = TerrainElevation(directory: try writeGrid(), name: Grid.name)
        XCTAssertTrue(terrain.isAvailable, "the made-up grid did not load: \(terrain.status)")
        let centre = F3Coord(latDeg: 40.0, lonDeg: -100.0)
        let plan = Flight3DBridge.plan(centre: centre, terrain: terrain)
        XCTAssertEqual(plan, Flight3DTerrainPlan.make(centre: centre, latMaxDeg: Grid.latMaxDeg, lonMinDeg: Grid.lonMinDeg,
                                                      cellsPerDegree: Grid.cellsPerDegree),
                       "the plan is anchored on the grid's own header, not on the bundled grid's")
        let window = Flight3DBridge.terrainWindow(plan: plan, terrain: terrain)
        XCTAssertEqual(window.rowStart, plan.readRowStart)
        XCTAssertEqual(window.colStart, plan.readColStart)
        XCTAssertEqual(window.rows, plan.readRows)
        XCTAssertEqual(window.cols, plan.readCols)
        XCTAssertEqual(window.latMaxDeg, Grid.latMaxDeg)
        XCTAssertEqual(window.lonMinDeg, Grid.lonMinDeg)
        XCTAssertEqual(window.cellsPerDegree, Grid.cellsPerDegree)
        XCTAssertEqual(window.heightsM.count, plan.readRows * plan.readCols)

        var inside = 0, outside = 0, holes = 0
        var wrong: [String] = []
        for r in 0 ..< window.rows {
            for c in 0 ..< window.cols {
                let row = window.rowStart + r, col = window.colStart + c
                let got = window.heightsM[r * window.cols + c]
                var written = Grid.noData
                if row >= 0, row < Grid.rows, col >= 0, col < Grid.cols {
                    written = Grid.value(row: row, col: col)
                    inside += 1
                    if written == Grid.noData { holes += 1 }
                } else {
                    outside += 1
                }
                let cellCentre = Coord(lat: Grid.latMaxDeg - (Double(row) + 0.5) / Grid.cellsPerDegree,
                                       lon: Grid.lonMinDeg + (Double(col) + 0.5) / Grid.cellsPerDegree)
                let looked = terrain.elevationM(at: cellCentre).flatMap { Int16(exactly: $0) } ?? Grid.noData
                if (got != written || got != looked) && wrong.count < 5 {
                    wrong.append("cell (\(row), \(col)): window \(got), file \(written), lookup \(looked)")
                }
            }
        }
        XCTAssertTrue(wrong.isEmpty, "the window is not the app's elevation lookup, cell for cell: \(wrong)")
        XCTAssertEqual(inside, Grid.rows * Grid.cols, "the block about the grid's middle covers the whole made-up grid")
        XCTAssertGreaterThan(outside, 0, "part of the block lies outside the grid, and is no data")
        XCTAssertGreaterThan(holes, 100, "the grid has cells with no value, and they stay no data")
    }

    func testMissingGridStillBuildsASceneWithNoTerrainChip() throws {
        let missing = TerrainElevation(headerURL: nil, binURL: nil)
        XCTAssertFalse(missing.isAvailable)
        XCTAssertNil(missing.gridHeader)
        let centre = Support.klax
        let fallback = Flight3DBridge.fallbackGrid
        let plan = Flight3DBridge.plan(centre: centre, terrain: missing)
        XCTAssertEqual(plan, Flight3DTerrainPlan.make(centre: centre, latMaxDeg: fallback.latMaxDeg,
                                                      lonMinDeg: fallback.lonMinDeg,
                                                      cellsPerDegree: fallback.cellsPerDegree))
        let window = Flight3DBridge.terrainWindow(plan: plan, terrain: missing)
        XCTAssertEqual(window.heightsM.count, plan.readRows * plan.readCols)
        XCTAssertGreaterThan(window.heightsM.count, 0)
        XCTAssertTrue(window.heightsM.allSatisfy { $0 == Flight3DTerrainWindow.noData })

        let now = Support.sceneClockS
        let inputs = Flight3DInputs(ownship: Support.ownship(at: centre, altitudeFt: 5_000, trackDeg: 90), contacts: [],
                                    ownTail: nil, layers: Support.allLayersOn, theme: .day, thermalSlow: false,
                                    sceneSignature: 1)
        var engine = Flight3DEngine()
        engine.ingest(inputs, nowS: now)
        let need = try XCTUnwrap(engine.sceneNeed(nowS: now), "a position is enough to ask for a scene")
        let request = Flight3DSceneRequest(epoch: need.epoch, plan: Flight3DBridge.plan(centre: need.centre, terrain: missing),
                                           volumes: [], route: [], sceneTopM: need.sceneTopM, theme: .day,
                                           signature: need.signature)
        let scene = Flight3DSceneBuilder.build(request, window: Flight3DBridge.terrainWindow(plan: request.plan,
                                                                                            terrain: missing))
        XCTAssertFalse(scene.surface.hasAnyData)
        engine.adopt(scene)
        var frame = Flight3DFrame()
        var labels: [Flight3DLabel] = []
        XCTAssertTrue(engine.compose(nowS: now, viewport: Support.tabletViewport, frame: &frame, labels: &labels),
                      "with no terrain the picture is still drawn: airspace and traffic do not need it")
        let status = engine.status(nowS: now)
        XCTAssertTrue(status.chips.contains { $0.text == Flight3DWording.noTerrain },
                      "the pilot is told there is no terrain here: \(status.chips.map(\.text))")
        XCTAssertEqual(status.cover, .none)
    }

    // MARK: - Airspace

    func testAirspaceLimitMapping() throws {
        XCTAssertEqual(Flight3DBridge.limit(ft: nil, agl: false), .missing)
        XCTAssertEqual(Flight3DBridge.limit(ft: nil, agl: nil), .missing)
        XCTAssertEqual(Flight3DBridge.limit(ft: 0, agl: false), .surface)
        XCTAssertEqual(Flight3DBridge.limit(ft: -50, agl: true), .surface)
        XCTAssertEqual(Flight3DBridge.limit(ft: 99_999, agl: false), .unlimited)
        XCTAssertEqual(Flight3DBridge.limit(ft: 120_000, agl: nil), .unlimited)
        XCTAssertEqual(Flight3DBridge.limit(ft: 2_500, agl: true), .agl(ft: 2_500))
        XCTAssertEqual(Flight3DBridge.limit(ft: 2_500, agl: false), .msl(ft: 2_500))
        XCTAssertEqual(Flight3DBridge.limit(ft: 2_500, agl: nil), .unknownReference(ft: 2_500))

        let ring = square(about: Coord(lat: 40, lon: -100))
        let box = BBox(minLat: 39.9, minLon: -100.1, maxLat: 40.1, maxLon: -99.9)
        let classB = try XCTUnwrap(Flight3DBridge.volume(
            Airspace(id: 7, cls: "B", name: "CITY CLASS B", floorFt: 3_000, ceilingFt: 10_000, bb: box, rings: [ring])))
        XCTAssertEqual(classB.id, "as-7")
        XCTAssertEqual(classB.cls, .b)
        XCTAssertEqual(classB.name, "CITY CLASS B")
        XCTAssertEqual(classB.floor, .msl(ft: 3_000))
        XCTAssertEqual(classB.ceiling, .msl(ft: 10_000))
        XCTAssertEqual(classB.limitsText, "100/30")
        XCTAssertEqual(classB.rings.count, 1)
        XCTAssertEqual(classB.rings.first?.count, ring.count)
        XCTAssertEqual(classB.rings.first?.first, F3Coord(latDeg: ring[0].lat, lonDeg: ring[0].lon))
        XCTAssertFalse(classB.isLive)
        XCTAssertFalse(classB.isUpcoming)

        // Feet above ground REPLACE the sea level figure where the table carries them.
        let aboveGround = try XCTUnwrap(Flight3DBridge.volume(
            Airspace(id: 8, cls: "D", name: "FIELD CLASS D", floorFt: 0, ceilingFt: 4_200, bb: box, rings: [ring],
                     floorAGLFt: 700, ceilingAGLFt: 2_500)))
        XCTAssertEqual(aboveGround.floor, .agl(ft: 700))
        XCTAssertEqual(aboveGround.ceiling, .agl(ft: 2_500))
        XCTAssertEqual(aboveGround.limitsText, "25 AGL/7 AGL")

        // A raw ceiling of zero is "no ceiling stated", never the surface.
        let noCeiling = try XCTUnwrap(Flight3DBridge.volume(
            Airspace(id: 9, cls: "MOA", name: "RANGE MOA", floorFt: 0, ceilingFt: 0, bb: box, rings: [ring])))
        XCTAssertEqual(noCeiling.floor, .surface)
        XCTAssertEqual(noCeiling.ceiling, .missing)
        XCTAssertEqual(noCeiling.limitsText, "--/SFC")

        let standing = try XCTUnwrap(Flight3DBridge.volume(
            Airspace(id: 10, cls: "TFR", name: "STADIUM", floorFt: 0, ceilingFt: 99_999, bb: box, rings: [ring])))
        XCTAssertEqual(standing.name, "STADIUM (standing)", "a bundled restriction is not a live NOTAM, and says so")
        XCTAssertEqual(standing.ceiling, .unlimited)
        XCTAssertFalse(standing.isLive)

        XCTAssertNil(Flight3DBridge.volume(
            Airspace(id: 11, cls: "E", name: "SOMEWHERE", floorFt: 700, ceilingFt: 17_999, bb: box, rings: [ring])),
                     "a class the picture has no colour for is not drawn as some other class")
    }

    func testTestSupportMatchesBridgeOnRealTable() throws {
        let copies = try Support.allAirspace()
        let world = BBox(minLat: -90, minLon: -180, maxLat: 90, maxLon: 180)
        let table = NavDatabase.airspaces(intersecting: world)
        try XCTSkipIf(table.isEmpty, "the airspace table is not in this test host")
        XCTAssertEqual(table.count, NavDatabase.airspaceCount, "the whole table meets a box round the world")

        var byId: [String: Flight3DVolumeInput] = [:]
        for copy in copies { byId[copy.id] = copy }
        XCTAssertEqual(byId.count, copies.count, "every feature has its own id")

        var converted = 0
        var differences: [String] = []
        for row in table {
            guard let real = Flight3DBridge.volume(row) else { continue }
            converted += 1
            guard let copy = byId[real.id] else {
                if differences.count < 8 { differences.append("\(real.id) \(real.name): not in the test support's table") }
                continue
            }
            let same = real.cls == copy.cls && real.floor == copy.floor && real.ceiling == copy.ceiling
                && real.rings.count == copy.rings.count && real.limitsText == copy.limitsText && real.name == copy.name
            if !same && differences.count < 8 {
                differences.append("\(real.id) \(real.name): bridge \(real.cls) \(real.floor) \(real.ceiling) "
                    + "\(real.rings.count) rings \(real.limitsText); test support \(copy.cls) \(copy.floor) "
                    + "\(copy.ceiling) \(copy.rings.count) rings \(copy.limitsText)")
            }
        }
        XCTAssertTrue(differences.isEmpty, "the core's tests are run on a different table: \(differences)")
        XCTAssertEqual(converted, copies.count, "the same features are offered by both")
        XCTAssertGreaterThan(converted, 1_000, "the real table, not a stub")
    }

    func testLimitsTextIsChartAltText() {
        XCTAssertEqual(Flight3DBridge.limitsText(floor: (nil, false), ceiling: (99_999, false)), "UNL/--")
        XCTAssertEqual(Flight3DBridge.limitsText(floor: (0, false), ceiling: (18_000, false)), "FL180/SFC")
        XCTAssertEqual(Flight3DBridge.limitsText(floor: (2_500, true), ceiling: (10_000, false)), "100/25 AGL")
        let samples: [(ft: Int?, agl: Bool)] = [(nil, false), (0, false), (0, true), (700, true), (2_500, false),
                                               (17_999, false), (18_000, false), (45_000, false), (99_999, false)]
        for floor in samples {
            for ceiling in samples {
                let chart = AirspaceLabelAnnotation.altText(ceiling.ft, agl: ceiling.agl) + "/"
                    + AirspaceLabelAnnotation.altText(floor.ft, agl: floor.agl)
                XCTAssertEqual(Flight3DBridge.limitsText(floor: floor, ceiling: ceiling), chart)
                XCTAssertEqual(Support.altText(ceiling.ft, agl: ceiling.agl) + "/" + Support.altText(floor.ft, agl: floor.agl),
                               chart, "the test support's copy of the chart's altitude text has drifted")
            }
        }
    }

    func testNightAirspaceTableEqualsMapTheme() {
        let night = Flight3DPalette.make(.night)
        let chart = MapTheme.forTheme(.night)
        XCTAssertEqual(Flight3DAirspaceClass.allCases.count, 9)
        for cls in Flight3DAirspaceClass.allCases {
            assertSameColour(night.airspace(cls), chart.airspaceColor(cls.rawValue), "night \(cls.rawValue)")
        }
    }

    func testDayAirspaceTableEqualsChartMapView() {
        XCTAssertEqual(Flight3DAirspaceClass.allCases.count, 9)
        for theme in [Flight3DTheme.day, .cockpit] {
            let palette = Flight3DPalette.make(theme)
            for cls in Flight3DAirspaceClass.allCases {
                assertSameColour(palette.airspace(cls), ChartMapView.Coordinator.airspaceColor(cls.rawValue),
                                 "\(theme) \(cls.rawValue)")
            }
        }
    }

    // MARK: - Live restrictions

    func testTfrNilAglFlagIsUnknownReferenceNotMsl() throws {
        let ring = square(about: Coord(lat: 39, lon: -106))
        let now = Date()
        // The restriction as a whole says "sea level"; its area does not say. The area is what is drawn.
        let unstated = restriction(areas: [TFRArea(ring: ring, floorFt: 400, ceilingFt: 3_000)], floorAGL: false,
                                   ceilingAGL: false)
        let one = try XCTUnwrap(Flight3DBridge.volumes(unstated, now: now).first)
        XCTAssertEqual(one.floor, .unknownReference(ft: 400), "a limit with no stated reference is not sea level")
        XCTAssertEqual(one.ceiling, .unknownReference(ft: 3_000))
        XCTAssertEqual(one.limitsText, "30/4", "the label reads as the chart's does")

        let stated = restriction(areas: [TFRArea(ring: ring, floorFt: 400, ceilingFt: 3_000, floorAGL: true,
                                                 ceilingAGL: false)])
        let two = try XCTUnwrap(Flight3DBridge.volumes(stated, now: now).first)
        XCTAssertEqual(two.floor, .agl(ft: 400))
        XCTAssertEqual(two.ceiling, .msl(ft: 3_000))
        XCTAssertEqual(two.limitsText, "30/4 AGL")

        let open = restriction(areas: [TFRArea(ring: ring, floorFt: 0, ceilingFt: 99_999)])
        let three = try XCTUnwrap(Flight3DBridge.volumes(open, now: now).first)
        XCTAssertEqual(three.floor, .surface, "the surface and unlimited need no reference")
        XCTAssertEqual(three.ceiling, .unlimited)
    }

    func testTfrExpiredSkippedUpcomingMarked() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let first = TFRArea(ring: square(about: Coord(lat: 39, lon: -106)), floorFt: 0, ceilingFt: 3_000, floorAGL: false,
                            ceilingAGL: false)
        let second = TFRArea(ring: square(about: Coord(lat: 39.5, lon: -106)), floorFt: 0, ceilingFt: 8_000,
                             floorAGL: false, ceilingAGL: false)

        let expired = restriction(areas: [first], effective: now.addingTimeInterval(-7_200),
                                  expires: now.addingTimeInterval(-60))
        XCTAssertTrue(Flight3DBridge.volumes(expired, now: now).isEmpty, "a restriction that has ended is not drawn")

        let upcoming = restriction(areas: [first], effective: now.addingTimeInterval(3_600))
        let later = try XCTUnwrap(Flight3DBridge.volumes(upcoming, now: now).first)
        XCTAssertTrue(later.isUpcoming)
        XCTAssertTrue(later.isLive)

        let active = restriction(id: "6/5198", areas: [first, second], effective: now.addingTimeInterval(-60),
                                 expires: now.addingTimeInterval(3_600))
        let both = Flight3DBridge.volumes(active, now: now)
        XCTAssertEqual(both.map(\.id), ["tfr-6/5198-0", "tfr-6/5198-1"])
        XCTAssertEqual(both.map(\.name), ["TFR 6/5198", "TFR 6/5198"])
        XCTAssertEqual(both.map(\.cls), [.tfr, .tfr])
        XCTAssertEqual(both.map(\.ceiling), [.msl(ft: 3_000), .msl(ft: 8_000)], "each loop carries its own area's limits")
        XCTAssertTrue(both.allSatisfy { $0.isLive && !$0.isUpcoming })
        XCTAssertTrue(both.allSatisfy { $0.rings.count == 1 })

        let undated = restriction(areas: [first])
        XCTAssertEqual(Flight3DBridge.volumes(undated, now: now).count, 1, "no dates given: in effect")

        // An area with no outline is skipped; the loop after it keeps the number it would have had.
        let line = TFRArea(ring: [Coord(lat: 39, lon: -106), Coord(lat: 39.1, lon: -106)], floorFt: 0, ceilingFt: 1_000)
        XCTAssertEqual(Flight3DBridge.volumes(restriction(areas: [line, second]), now: now).map(\.id), ["tfr-6/5198-1"])
    }

    // MARK: - Traffic

    private func assertVertical(_ ac: Aircraft, _ own: OwnAltitudes, is expected: Flight3DTrafficVertical,
                                tag: String?, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        let got = Flight3DBridge.vertical(of: ac, own: own)
        XCTAssertEqual(got.0, expected, why, file: file, line: line)
        XCTAssertEqual(got.1, tag, why, file: file, line: line)
    }

    func testVerticalClassificationMatchesTrafficAltitude() throws {
        let gpsOnly = OwnAltitudes(ellipsoidFt: 5_000)
        let both = OwnAltitudes(ellipsoidFt: 5_000, pressureFt: 4_800)

        let parked = aircraft(baroFt: 500, geomFt: 600, onGround: true)
        assertVertical(parked, both, is: .onGround, tag: nil, "an aircraft on the ground has no height to compare")
        XCTAssertNil(TrafficAltitude.differenceFt(of: parked, from: both))

        let geometric = aircraft(baroFt: 5_100, geomFt: 5_500)
        assertVertical(geometric, both, is: .relative(differenceFt: 500), tag: "+5",
                       "two GPS heights above the same ellipsoid are compared first")
        XCTAssertEqual(TrafficAltitude.differenceFt(of: geometric, from: both), 500)

        let pressure = aircraft(baroFt: 4_000)
        assertVertical(pressure, both, is: .relative(differenceFt: -800), tag: "-8", "failing that, two pressure altitudes")
        XCTAssertEqual(TrafficAltitude.differenceFt(of: pressure, from: both), -800)

        assertVertical(pressure, gpsOnly, is: .uncomparable, tag: nil,
                       "a pressure altitude is never measured against a GPS height")
        XCTAssertNil(TrafficAltitude.differenceFt(of: pressure, from: gpsOnly))
        assertVertical(geometric, OwnAltitudes(), is: .uncomparable, tag: nil, "the pilot's own altitude is not known")

        assertVertical(aircraft(), both, is: .unknown, tag: nil, "the aircraft reports no altitude at all")

        // The chart shows no number for a difference outside its range, and neither does the picture.
        let absurd = aircraft(geomFt: 400_000)
        XCTAssertNil(TrafficAltitude.hundreds(try XCTUnwrap(TrafficAltitude.differenceFt(of: absurd, from: both))))
        assertVertical(absurd, both, is: .uncomparable, tag: nil, "a difference the chart refuses to print")
    }

    func testTagIsTrafficAltitudeTagVerbatim() throws {
        let own = OwnAltitudes(ellipsoidFt: 6_000)
        for differenceFt in [-7_000, -1_000, -149, -50, -49, 0, 49, 50, 149, 500, 12_300] {
            let ac = aircraft(geomFt: 6_000 + differenceFt)
            let d = try XCTUnwrap(TrafficAltitude.differenceFt(of: ac, from: own))
            let chart = TrafficAltitude.tag(hundreds: try XCTUnwrap(TrafficAltitude.hundreds(d)))
            let (vertical, tag) = Flight3DBridge.vertical(of: ac, own: own)
            XCTAssertEqual(tag, chart, "\(differenceFt) ft")
            XCTAssertEqual(vertical, .relative(differenceFt: d))
            XCTAssertEqual(TrafficAltitude.tags(for: [ac], own: own)[ac.hex], tag, "the tag the chart draws beside it")
        }
        XCTAssertEqual(Flight3DBridge.vertical(of: aircraft(geomFt: 6_500), own: own).1, "+5")
        XCTAssertEqual(Flight3DBridge.vertical(of: aircraft(geomFt: 5_300), own: own).1, "-7")
        XCTAssertEqual(Flight3DBridge.vertical(of: aircraft(geomFt: 6_020), own: own).1, "0")
    }

    func testContactMapsEveryField() throws {
        let fetched = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let ac = Aircraft(hex: "a1b2c3", callsign: "UAL123", registration: "N12345", typeCode: "B738", lat: 40.25,
                          lon: -100.5, altBaroFt: 7_000, altGeomFt: 7_400, verticalRateFpm: -640, category: "A3",
                          onGround: false, gsKt: 250, trackDeg: 271, squawk: "1200", distanceNm: 12, fetchedAt: fetched,
                          seenSec: 9, seenPosSec: 3)
        let own = OwnAltitudes(ellipsoidFt: 6_000)
        let contact = try XCTUnwrap(Flight3DBridge.contact(ac, own: own, isDemo: false))
        XCTAssertEqual(contact.id, "a1b2c3")
        XCTAssertEqual(contact.name, "UAL123")
        XCTAssertEqual(contact.callsign, "UAL123")
        XCTAssertEqual(contact.registration, "N12345")
        XCTAssertEqual(contact.position, F3Coord(latDeg: 40.25, lonDeg: -100.5))
        XCTAssertEqual(contact.vertical, .relative(differenceFt: 1_400))
        XCTAssertEqual(contact.altitudeTag, "+14")
        XCTAssertEqual(contact.trackDeg, 271)
        XCTAssertEqual(contact.groundSpeedKt, 250)
        XCTAssertEqual(contact.verticalRateFpm, -640)
        XCTAssertEqual(contact.reportAtS, fetched.timeIntervalSinceReferenceDate - 3, accuracy: 1e-6,
                       "the report time is when the POSITION was last heard")
        XCTAssertEqual(contact.reportAtS, ac.lastSeen.timeIntervalSinceReferenceDate)
        XCTAssertFalse(contact.isDemo)

        var unnamed = ac
        unnamed.callsign = nil
        let byTail = try XCTUnwrap(Flight3DBridge.contact(unnamed, own: own, isDemo: true))
        XCTAssertEqual(byTail.name, "N12345", "with no callsign the chart labels it by its registration")
        XCTAssertNil(byTail.callsign)
        XCTAssertTrue(byTail.isDemo)

        var nowhere = ac
        nowhere.lat = nil
        XCTAssertNil(Flight3DBridge.contact(nowhere, own: own, isDemo: false), "a report with no position is not drawn")
    }

    func testTrafficOnAndNoteFollowTrafficFeed() {
        let seeded = [aircraft(hex: "aaaaaa"), aircraft(hex: "bbbbbb", lat: nil, lon: nil)]
        func layer(_ feed: TrafficFeedState, link: Bool = false, _ contacts: [Aircraft] = [])
            -> (on: Bool, note: String?, withoutPosition: Int) {
            Flight3DBridge.trafficLayer(feed: feed, stratuxLink: link, aircraft: contacts)
        }
        XCTAssertFalse(layer(.off).on, "off, no receiver, no contacts: the layer is off")
        XCTAssertNil(layer(.off).note)
        XCTAssertTrue(layer(.off, link: true).on, "a Stratux supplies traffic while the online layer is off")
        XCTAssertTrue(layer(.off, seeded).on, "seeded contacts are drawn, so the layer is on")
        XCTAssertNil(layer(.off, seeded).note)
        XCTAssertEqual(layer(.off, seeded).withoutPosition, 1)
        XCTAssertEqual(layer(.liveWithAircraft, seeded).withoutPosition, 1)
        XCTAssertEqual(layer(.liveEmpty).withoutPosition, 0)

        let states: [TrafficFeedState] = [.loading, .failed("timed out"), .liveEmpty, .liveWithAircraft, .stratux,
                                          .waitingForCenter, .idleUnexpected, .paused("Traffic paused — Standby is on")]
        for state in states {
            XCTAssertTrue(layer(state).on, "\(state)")
            XCTAssertEqual(layer(state).note, state.pillText, "\(state): the feed's own sentence, word for word")
        }
        XCTAssertEqual(layer(.loading).note, "Loading traffic…")
        XCTAssertEqual(layer(.liveEmpty).note, "Traffic live — no aircraft nearby",
                       "an empty sky is said to be empty, so it cannot be taken for a dead feed")
        XCTAssertNotNil(layer(.failed("timed out")).note)
        XCTAssertNil(layer(.liveWithAircraft, seeded).note, "the aircraft are their own evidence")
        XCTAssertNil(layer(.stratux).note)
    }

    // MARK: - The aircraft itself

    func testIntegrityLadderMapping() {
        XCTAssertEqual(Flight3DBridge.integrity(.unknown, isLastKnown: false), .normal)
        XCTAssertEqual(Flight3DBridge.integrity(.nominal, isLastKnown: false), .normal)
        XCTAssertEqual(Flight3DBridge.integrity(.degraded, isLastKnown: false), .caution)
        XCTAssertEqual(Flight3DBridge.integrity(.unreliable, isLastKnown: false), .warning)
        XCTAssertEqual(Flight3DBridge.integrity(.suspect, isLastKnown: false), .warning)
        for state in [GPSIntegrityState.unknown, .nominal, .degraded, .unreliable, .suspect] {
            XCTAssertEqual(Flight3DBridge.integrity(state, isLastKnown: true), .normal,
                           "\(state): a last known position has no live signal to draw a ring for")
        }
    }

    func testAwarenessOnlyFromDeviceReading() throws {
        let nothing = quietModel()
        let none = Flight3DBridge.ownship(model: nothing, feed: feed(nothing))
        XCTAssertEqual(none.receiver, .none)
        XCTAssertNil(none.position)
        XCTAssertNil(none.awareness)
        XCTAssertEqual(none.awarenessMissing, .noAltitude)

        try XCTSkipUnless(TerrainElevation.shared.status == .ready, "no bundled grid")
        let m = flyingModel(from: Coord(lat: 42.40, lon: -71.29), altitudeM: 1_500)
        let reading = try XCTUnwrap(m.aglResult.reading, "a good fix over the bundled grid has a height above ground")
        let device = Flight3DBridge.ownship(model: m, feed: feed(m))
        XCTAssertEqual(device.receiver, .device)
        XCTAssertFalse(device.isLastKnown)
        XCTAssertFalse(device.altitudeIsOld)
        XCTAssertEqual(try XCTUnwrap(device.altitudeMSLm), 1_500, accuracy: 0.01)
        XCTAssertEqual(device.position, m.presentPosition.map { F3Coord(latDeg: $0.lat, lonDeg: $0.lon) })
        XCTAssertEqual(device.trackDeg, 0)
        XCTAssertEqual(device.groundSpeedKt, 116)
        XCTAssertEqual(device.fixAtS, m.gpsReadout.at?.timeIntervalSinceReferenceDate)
        let awareness = try XCTUnwrap(device.awareness, "the tablet's own current altitude carries an accuracy")
        XCTAssertEqual(awareness.altitudeMSLm, reading.altitudeMSLm)
        XCTAssertEqual(awareness.terrainUnderM, reading.terrainElevationM)
        XCTAssertEqual(awareness.marginM, reading.verticalAccuracyM + TerrainElevation.peakUnderReadM, accuracy: 1e-6,
                       "the margin is the receiver's accuracy plus what the grid can under-read, in metres")

        // A Stratux takes over. Whatever height above ground the model still holds was worked out from the
        // tablet's altitude, and it must not be used: the altitude drawn is now another receiver's.
        let position = try XCTUnwrap(m.presentPosition)
        m.ingestStratuxGPS(StratuxGPS(coordinate: position, fixQuality: 1, satellites: 9, altMSLft: 4_900,
                                      groundSpeedKt: 116, trackDeg: 0))
        let stratux = Flight3DBridge.ownship(model: m, feed: feed(m))
        XCTAssertEqual(stratux.receiver, .stratux)
        XCTAssertEqual(try XCTUnwrap(stratux.altitudeMSLm), 4_900 / GPSReadout.mToFt, accuracy: 0.01)
        XCTAssertNil(stratux.awareness, "a Stratux altitude comes with no accuracy, so it colours no terrain")
        XCTAssertEqual(stratux.awarenessMissing, .noAccuracy)
    }

    func testOwnshipSmoothingMatchesOwnshipMotion() throws {
        XCTAssertEqual(Flight3DLimits.ownshipMaxExtrapolationS, OwnshipMotion.maxExtrapolationS)
        XCTAssertEqual(Flight3DLimits.ownshipMinExtrapolationKt, OwnshipMotion.minSpeedKt)
        XCTAssertEqual(Flight3DLimits.ownshipEaseS, OwnshipMotion.catchUpS)
        XCTAssertEqual(Flight3DLimits.ownshipSnapNm, OwnshipMotion.snapDistanceNm)
        XCTAssertEqual(Flight3DLimits.yawFreezeBelowKt, OwnshipMotion.minCourseSpeedKt)

        let start = F3Coord(latDeg: 40.0, lonDeg: -100.0)
        let plan = Support.plan(centre: start)
        let surface = Flight3DTerrainBuilder.surface(window: Support.syntheticWindow(plan: plan) { _, _ in 300 }, plan: plan)
        let t0 = Support.sceneClockS
        // One second of flight east at 120 kt is 62 m. The second fix is 30 m off that line (a correction that
        // is eased in); the third is 0.3 NM away (a different place, taken at once).
        let second = Flight3DGeo.destination(from: Flight3DGeo.destination(from: start, bearingDeg: 90, distanceNm: 0.0333),
                                             bearingDeg: 0, distanceNm: 30 / Flight3DGeo.metersPerNm)
        let third = Flight3DGeo.destination(from: second, bearingDeg: 45, distanceNm: 0.3)
        let fixes: [(atS: Double, coord: F3Coord)] = [(0, start), (1.0, second), (2.0, third)]
        let instants = [0.0, 0.2, 0.5, 1.0, 1.1, 1.4, 2.0, 2.1, 2.5, 3.0]
        XCTAssertEqual(instants.count, 10)

        var chart = OwnshipMotion()
        var picture = Flight3DOwnshipFilter()
        var given = 0
        var worstM = 0.0
        for instant in instants {
            // Step both at this instant with what they held, then hand both any fix that arrives now.
            if instant > 0 || given > 0 {
                let onChart = try XCTUnwrap(chart.position(at: Date(timeIntervalSinceReferenceDate: t0 + instant)))
                let pose = try XCTUnwrap(picture.pose(nowS: t0 + instant, frame: surface.frame, surface: surface))
                let apartM = Geo.nmBetween(onChart, Coord(lat: pose.coord.latDeg, lon: pose.coord.lonDeg))
                    * Flight3DGeo.metersPerNm
                worstM = max(worstM, apartM)
                XCTAssertLessThanOrEqual(apartM, 5, "the two pictures of the aircraft are \(apartM) m apart at \(instant) s")
            }
            guard given < fixes.count, fixes[given].atS == instant else { continue }
            let fix = fixes[given]
            given += 1
            chart.ingest(Coord(lat: fix.coord.latDeg, lon: fix.coord.lonDeg), trackDeg: 90, speedKt: 120,
                         at: Date(timeIntervalSinceReferenceDate: t0 + instant))
            var input = Support.ownship(at: fix.coord, altitudeFt: 6_000, trackDeg: 90, groundSpeedKt: 120)
            input.fixAtS = t0 + instant
            picture.ingest(input, nowS: t0 + instant)
            // Both take a first fix, and a far one, at once.
            let onChart = try XCTUnwrap(chart.position(at: Date(timeIntervalSinceReferenceDate: t0 + instant)))
            let pose = try XCTUnwrap(picture.pose(nowS: t0 + instant, frame: surface.frame, surface: surface))
            let apartM = Geo.nmBetween(onChart, Coord(lat: pose.coord.latDeg, lon: pose.coord.lonDeg))
                * Flight3DGeo.metersPerNm
            XCTAssertLessThanOrEqual(apartM, 5, "\(apartM) m apart on the fix at \(instant) s")
        }
        XCTAssertEqual(given, fixes.count, "every fix was handed to both")
        XCTAssertGreaterThan(Geo.nmBetween(Coord(lat: second.latDeg, lon: second.lonDeg),
                                           Coord(lat: third.latDeg, lon: third.lonDeg)),
                             OwnshipMotion.snapDistanceNm, "the third fix is far enough to be taken at once")
        XCTAssertLessThan(worstM, 5)
    }

    // MARK: - The source key

    func testSourceKeyEqualForUnchangedModel() {
        let m = quietModel()
        let here = Flight3DFeed(ownship: Coord(lat: 40, lon: -100), courseDeg: 90, speedKt: 120, integrity: .nominal,
                                route: [Coord(lat: 40, lon: -100), Coord(lat: 41, lon: -99)])
        let first = Flight3DBridge.sourceKey(model: m, feed: here, airspaceCount: 2_829)
        XCTAssertEqual(first, Flight3DBridge.sourceKey(model: m, feed: here, airspaceCount: 2_829),
                       "a model that did not change is not converted again")
        // The key carries what the conversion reads.
        XCTAssertEqual(first.theme, m.theme)
        XCTAssertEqual(first.showAirspace, m.showAirspace)
        XCTAssertEqual(first.showTFRs, m.showTFRs)
        XCTAssertEqual(first.readout, m.gpsReadout)
        XCTAssertEqual(first.own, m.ownAltitudes)
        XCTAssertEqual(first.aircraftCount, m.aircraft.count)
        XCTAssertEqual(first.tfrCount, m.tfrs.count)
        XCTAssertTrue(first.thermal)

        var turned = here
        turned.courseDeg = 95
        XCTAssertNotEqual(first, Flight3DBridge.sourceKey(model: m, feed: turned, airspaceCount: 2_829))
        XCTAssertNotEqual(first, Flight3DBridge.sourceKey(model: m, feed: here, airspaceCount: nil),
                          "the table having been read is a change: the layer line depends on it")
        var rerouted = here
        rerouted.route.append(Coord(lat: 42, lon: -98))
        XCTAssertNotEqual(first, Flight3DBridge.sourceKey(model: m, feed: rerouted, airspaceCount: 2_829))
        XCTAssertEqual(first, Flight3DBridge.sourceKey(model: m, feed: here, airspaceCount: 2_829))

        // And an equal key means equal inputs: nothing the conversion reads is missing from the key.
        let now = Date().timeIntervalSinceReferenceDate
        XCTAssertEqual(Flight3DBridge.inputs(model: m, feed: here, airspaceCount: 2_829, nowS: now),
                       Flight3DBridge.inputs(model: m, feed: here, airspaceCount: 2_829, nowS: now))
    }

    // MARK: - Entering and leaving

    func testFlight3DNeverPersistedAndOffAtLaunch() {
        let m = quietModel()
        XCTAssertFalse(m.flight3DActive, "a cold start never opens the 3D view")
        m.flight3DActive = true
        XCTAssertTrue(m.flight3DShown(sceneActive: true))
        XCTAssertFalse(m.flight3DShown(sceneActive: false), "a Metal view is never drawn in the background")

        let keys = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.lowercased().contains("flight3d") }
        XCTAssertTrue(keys.isEmpty, "the 3D view is remembered somewhere: \(keys)")
        XCTAssertFalse(quietModel().flight3DActive, "the next launch starts on the chart")

        m.exitFlight3D()
        XCTAssertFalse(m.flight3DActive)
        XCTAssertNil(m.transientMessage, "closing it by hand needs no explanation")
        m.exitFlight3D(say: Flight3DWording.closedForChart)
        XCTAssertNil(m.transientMessage, "nothing is said about closing a view that was not open")
    }

    func testEntryRefusedWhileThermalSerious() {
        let m = AppModel()
        m.thermalSerious = true
        m.requestFlight3D()
        XCTAssertFalse(m.flight3DActive, "a hot device does not open a view that would be closed again")
        XCTAssertEqual(m.transientMessage?.text, Flight3DWording.hot)
        XCTAssertEqual(m.transientMessage?.tone, .warn)

        m.thermalSerious = false
        m.requestFlight3D()
        XCTAssertTrue(m.flight3DActive)
    }

    func testArmEmergencyClosesFlight3DAndSaysWhy() {
        let keys = ["atc.diagnosticsEnabled", "atc.map.lz", "atc.map.lzEnergy"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(keys, saved) { UserDefaults.standard.set(v, forKey: k) }
        }
        let m = quietModel()
        m.flight3DActive = true
        m.armEmergency(compact: true)
        XCTAssertFalse(m.flight3DActive, "the nearest-airport list and the glide bands are on the chart")
        XCTAssertEqual(m.transientMessage?.text, Flight3DWording.closedForEmergency)
        XCTAssertEqual(m.selectedTab, .map)

        // Arming again, with the chart already in front, says nothing more about the 3D view.
        m.armEmergency(compact: true)
        XCTAssertFalse(m.flight3DActive)
    }

    func testSelectMapObjectTwiceClosesFlight3DBothTimes() {
        let m = quietModel()
        let picked = IdentifiedObject(kind: .airport, ident: "KSUN", coord: Coord(lat: 43.5044, lon: -114.2962),
                                      onRoute: false)
        m.flight3DActive = true
        m.selectMapObject(picked)
        XCTAssertFalse(m.flight3DActive, "a pick asks to see the chart")
        XCTAssertEqual(m.transientMessage?.text, Flight3DWording.closedForChart)
        let firstMessage = m.transientMessage?.id

        // The same object again changes neither the highlight nor the focus; the 3D view must close all the same.
        m.flight3DActive = true
        m.selectMapObject(picked)
        XCTAssertFalse(m.flight3DActive, "picking the same object a second time closes the 3D view too")
        XCTAssertEqual(m.transientMessage?.text, Flight3DWording.closedForChart)
        XCTAssertNotEqual(m.transientMessage?.id, firstMessage, "and says so again")
    }

    func testBatteryTagSaysEng3dOnlyWhenShown() {
        let m = quietModel()
        XCTAssertFalse(m.batteryActivityTag.contains("eng:3d"))
        m.flight3DActive = true
        XCTAssertTrue(m.batteryActivityTag.contains("eng:3d"), m.batteryActivityTag)

        m.showRouteMap = true
        XCTAssertFalse(m.batteryActivityTag.contains("eng:3d"), "under the route map the chart is what draws")
        m.showRouteMap = false
        m.standby = true
        XCTAssertFalse(m.batteryActivityTag.contains("eng:3d"), "standby shows the chart")
        m.standby = false
        m.selectedTab = .plates
        XCTAssertFalse(m.batteryActivityTag.contains("eng:3d"), "another tab is in front")
        m.selectedTab = .map
        XCTAssertTrue(m.batteryActivityTag.contains("eng:3d"))

        m.flight3DActive = false
        XCTAssertFalse(m.batteryActivityTag.contains("eng:3d"))
    }
}
#endif
