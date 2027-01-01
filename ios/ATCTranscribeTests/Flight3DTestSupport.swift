import XCTest
@testable import ATCTranscribe

/// Shared helpers for the Flight 3D tests: where the repository is, the source scanner the scan classes
/// share, and the bundled terrain grid and airspace table read WITHOUT any app type.
///
/// # Why the data readers are written again here
///
/// The pure core compiles on Linux, where `TerrainElevation`, `NavDatabase` and the bridge do not. The
/// tests that draw real scenes (Rainier, KLAX, ...) must still see exactly what the device sees, so the
/// two readers below mirror the app's decode step for step, and a Mac-side test
/// (`Flight3DBridgeTests.testTestSupportMatchesBridgeOnRealTable`) compares them with the bridge on every
/// feature of the table. ⚠️ A change to `Flight3DBridge.volume(_:)`, `limit(ft:agl:)` or the airspace
/// decode must be made here too, or the Linux pictures stop being the device's pictures.
///
/// # Skip or fail
///
/// Real-data helpers `XCTSkip` when the repository is not on this machine. The scan classes use
/// `requireRepoIOSDir()`, which FAILS instead: a scan that silently skipped would report a clean core
/// without having read it.
enum Flight3DTestSupport {

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    // MARK: - Repository

    /// The repository's `ios` directory: `OBELISK_REPO_IOS` when set (the Linux harness mounts it), else the
    /// directory two levels above this file (file -> `ATCTranscribeTests` -> `ios`) when it holds the app's
    /// resources, else nil.
    static func repoIOSDir(filePath: String = #filePath) -> URL? {
        if let env = ProcessInfo.processInfo.environment["OBELISK_REPO_IOS"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        let ios = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        let resources = ios.appendingPathComponent("ATCTranscribe/Resources").path
        guard FileManager.default.fileExists(atPath: resources, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return ios
    }

    /// `repoIOSDir()`, but a missing directory is a FAILURE. For the source-scanning classes.
    static func requireRepoIOSDir(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        guard let ios = repoIOSDir() else {
            XCTFail("the repository's ios directory was not found: set OBELISK_REPO_IOS", file: file, line: line)
            throw Failure(description: "the repository's ios directory was not found")
        }
        return ios
    }

    // MARK: - Source scanning

    struct SourceFile {
        let name: String
        let text: String
    }

    /// One string literal segment of a source file (the text between two quotes, or between a quote and an
    /// interpolation), with the line it starts on.
    struct StringLiteral: Equatable {
        let line: Int
        let text: String
    }

    static let coreFolder = "ATCTranscribe/Core/Flight3D"
    static let platformFolder = "ATCTranscribe/UI/Flight3D"

    /// Every `.swift` file directly in `folder` (relative to the ios directory), sorted by name. A folder
    /// that cannot be listed, or a file that cannot be read, is a failure.
    static func swiftFiles(in folder: String, file: StaticString = #filePath, line: UInt = #line) throws -> [SourceFile] {
        let dir = try requireRepoIOSDir(file: file, line: line).appendingPathComponent(folder)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }.sorted()
        } catch {
            XCTFail("cannot list \(folder): \(error)", file: file, line: line)
            throw error
        }
        return try names.map { name in
            SourceFile(name: name, text: try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
        }
    }

    /// The source with `//` comments, `/* */` comments and the CONTENTS of string literals removed, so that
    /// what is left is identifiers and punctuation. Quotes stay (an emptied literal reads `""`), the code
    /// inside a `\( )` interpolation stays, and every newline stays, so line numbers still match the file.
    static func strippedOfCommentsAndStrings(_ source: String) -> String {
        scan(source).code
    }

    /// Every string literal segment of the source, in order.
    static func stringLiterals(in source: String) -> [StringLiteral] {
        scan(source).literals
    }

    /// True when `word` occurs in `text` as a whole identifier: not as part of a longer one. `Coord` is found
    /// in `let c: Coord?` and not in `F3Coord` or `Coordinate`. A word that begins or ends with punctuation
    /// (`Date()`, `Bundle.main`) is only held to the boundary on its identifier side.
    static func containsWord(_ word: String, in text: String) -> Bool {
        let needle = Array(word.utf8), hay = Array(text.utf8)
        guard let first = needle.first, let last = needle.last, hay.count >= needle.count else { return false }
        for start in 0 ... hay.count - needle.count where hay[start] == first {
            guard hay[start ..< start + needle.count].elementsEqual(needle) else { continue }
            let end = start + needle.count
            let openBefore = !isIdentifierByte(first) || start == 0 || !isIdentifierByte(hay[start - 1])
            let openAfter = !isIdentifierByte(last) || end == hay.count || !isIdentifierByte(hay[end])
            if openBefore && openAfter { return true }
        }
        return false
    }

    private static func isIdentifierByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b >= 0x80
    }

    /// A string we are inside an interpolation of: its delimiter, and how many parentheses are open.
    private struct Interpolation {
        let hashes: Int
        let multiline: Bool
        var depth: Int
    }

    private struct SourceScanner {
        let bytes: [UInt8]
        var index = 0
        var line = 1
        var code: [UInt8] = []
        var literals: [StringLiteral] = []
        var suspended: [Interpolation] = []

        func byte(_ offset: Int) -> UInt8? {
            let i = index + offset
            return i < bytes.count ? bytes[i] : nil
        }

        /// The number of `#` at `index + offset` onward.
        func hashRun(from offset: Int) -> Int {
            var n = 0
            while byte(offset + n) == 0x23 { n += 1 }
            return n
        }

        mutating func emitNewlineIfAny(_ b: UInt8) {
            if b == 0x0A { code.append(b); line += 1 }
        }

        mutating func skipLineComment() {
            while let b = byte(0), b != 0x0A { index += 1 }
        }

        /// Swift block comments nest.
        mutating func skipBlockComment() {
            var depth = 1
            index += 2
            while depth > 0, let b = byte(0) {
                if b == 0x2F, byte(1) == 0x2A { depth += 1; index += 2; continue }
                if b == 0x2A, byte(1) == 0x2F { depth -= 1; index += 2; continue }
                emitNewlineIfAny(b)
                index += 1
            }
            code.append(0x20)
        }

        /// Reads one string body from just after its opening quote to its closing quote, or to an
        /// interpolation, which suspends the string and returns to code.
        mutating func readString(hashes: Int, multiline: Bool) {
            var text: [UInt8] = []
            let startLine = line
            let quotes = multiline ? 3 : 1
            while let b = byte(0) {
                if b == 0x5C, hashRun(from: 1) >= hashes {
                    if byte(1 + hashes) == 0x28 {
                        suspended.append(Interpolation(hashes: hashes, multiline: multiline, depth: 1))
                        index += 2 + hashes
                        code.append(0x20)
                        break
                    }
                    if let escaped = byte(1 + hashes) { text.append(escaped); emitNewlineIfAny(escaped) }
                    index += 2 + hashes
                    continue
                }
                let closes = b == 0x22 && (!multiline || (byte(1) == 0x22 && byte(2) == 0x22))
                    && hashRun(from: quotes) >= hashes
                if closes {
                    index += quotes + hashes
                    code.append(0x22)
                    break
                }
                text.append(b)
                emitNewlineIfAny(b)
                index += 1
            }
            literals.append(StringLiteral(line: startLine, text: String(decoding: text, as: UTF8.self)))
        }

        /// One step in code: a comment, the start of a string, the end of an interpolation, or one byte kept.
        mutating func stepCode() {
            guard let b = byte(0) else { return }
            if b == 0x2F, byte(1) == 0x2F { skipLineComment(); return }
            if b == 0x2F, byte(1) == 0x2A { skipBlockComment(); return }
            let hashes = b == 0x23 ? hashRun(from: 0) : 0
            if byte(hashes) == 0x22, b == 0x22 || b == 0x23 {
                let multiline = byte(hashes + 1) == 0x22 && byte(hashes + 2) == 0x22
                index += hashes + (multiline ? 3 : 1)
                code.append(0x22)
                readString(hashes: hashes, multiline: multiline)
                return
            }
            if var top = suspended.last, b == 0x28 || b == 0x29 {
                top.depth += b == 0x28 ? 1 : -1
                suspended[suspended.count - 1] = top
                if top.depth == 0 {
                    suspended.removeLast()
                    index += 1
                    code.append(0x20)
                    readString(hashes: top.hashes, multiline: top.multiline)
                    return
                }
            }
            if b == 0x0A { line += 1 }
            code.append(b)
            index += 1
        }
    }

    private static func scan(_ source: String) -> (code: String, literals: [StringLiteral]) {
        var scanner = SourceScanner(bytes: Array(source.utf8))
        // Every step consumes at least one byte, so the loop is bounded by the length of the file.
        while scanner.index < scanner.bytes.count {
            let before = scanner.index
            scanner.stepCode()
            if scanner.index == before { scanner.index += 1 }
        }
        return (String(decoding: scanner.code, as: UTF8.self), scanner.literals)
    }

    // MARK: - Terrain

    struct GridHeader: Equatable {
        var latMaxDeg: Double
        var lonMinDeg: Double
        var cellsPerDegree: Double
        var rows: Int
        var cols: Int
        var noData: Int
    }

    /// The bundled grid's own header values. Synthetic scenes use them when the repository is not on this
    /// machine; a real-data test reads the header instead and never trusts these.
    static let bundledGrid = GridHeader(latMaxDeg: 50, lonMinDeg: -125, cellsPerDegree: 60, rows: 1_560, cols: 3_540,
                                        noData: -32_768)

    private static let terrainFolder = "ATCTranscribe/Resources/terrain"
    private static let terrainName = "terrain_conus"
    private static let airspacePath = "ATCTranscribe/Resources/nav/airspace.json"

    private struct GridHeaderDTO: Decodable {
        let latMax: Double
        let lonMin: Double
        let cellsPerDegree: Double
        let rows: Int
        let cols: Int
        let noData: Int
    }

    /// The header of the bundled terrain grid. `XCTSkip` when it is not on this machine.
    static func gridHeader() throws -> GridHeader {
        guard let ios = repoIOSDir() else { throw XCTSkip("the repository is not on this machine") }
        let url = ios.appendingPathComponent(terrainFolder).appendingPathComponent(terrainName + ".json")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("the bundled terrain grid is not on this machine") }
        let dto = try JSONDecoder().decode(GridHeaderDTO.self, from: data)
        return GridHeader(latMaxDeg: dto.latMax, lonMinDeg: dto.lonMin, cellsPerDegree: dto.cellsPerDegree,
                          rows: dto.rows, cols: dto.cols, noData: dto.noData)
    }

    /// The terrain plan the bridge would make for `centre` on the bundled grid.
    static func plan(centre: F3Coord) -> Flight3DTerrainPlan {
        let header = (try? gridHeader()) ?? bundledGrid
        return Flight3DTerrainPlan.make(centre: centre, latMaxDeg: header.latMaxDeg, lonMinDeg: header.lonMinDeg,
                                        cellsPerDegree: header.cellsPerDegree)
    }

    /// The plan's read block from the bundled grid, cell for cell what `Flight3DBridge.terrainWindow` gives
    /// on the device: the file is int16 little-endian, row-major, row 0 north; a cell outside the grid, or
    /// holding the header's no-data value, is `Flight3DTerrainWindow.noData`. `XCTSkip` when the grid is absent.
    static func terrainWindow(plan: Flight3DTerrainPlan) throws -> Flight3DTerrainWindow {
        let header = try gridHeader()
        guard let ios = repoIOSDir() else { throw XCTSkip("the repository is not on this machine") }
        let url = ios.appendingPathComponent(terrainFolder).appendingPathComponent(terrainName + ".bin")
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw XCTSkip("the bundled terrain grid is not on this machine")
        }
        defer { try? handle.close() }
        var heights = [Int16](repeating: Flight3DTerrainWindow.noData, count: max(plan.readRows * plan.readCols, 0))
        let colLo = max(plan.readColStart, 0), colHi = min(plan.readColStart + plan.readCols, header.cols)
        for r in 0 ..< max(plan.readRows, 0) where colLo < colHi {
            let row = plan.readRowStart + r
            guard row >= 0, row < header.rows else { continue }
            let byteCount = (colHi - colLo) * 2
            try handle.seek(toOffset: UInt64((row * header.cols + colLo) * 2))
            guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
                throw Failure(description: "the terrain grid is shorter than its header says (row \(row))")
            }
            let bytes = [UInt8](data)
            for k in 0 ..< colHi - colLo {
                let value = Int16(bitPattern: UInt16(bytes[2 * k]) | UInt16(bytes[2 * k + 1]) << 8)
                heights[r * plan.readCols + (colLo - plan.readColStart) + k] =
                    Int(value) == header.noData ? Flight3DTerrainWindow.noData : value
            }
        }
        return Flight3DTerrainWindow(rowStart: plan.readRowStart, colStart: plan.readColStart, rows: plan.readRows,
                                     cols: plan.readCols, latMaxDeg: header.latMaxDeg, lonMinDeg: header.lonMinDeg,
                                     cellsPerDegree: header.cellsPerDegree, heightsM: heights)
    }

    /// A made-up window for the plan's read block. `height` is asked once per cell with the cell's GLOBAL
    /// row and column (row 0 north, column 0 west: the indices `Flight3DTerrainWindow.cellM` takes) and
    /// answers metres, or nil for no data (a height that is not a number is no data too). `grid` must be the
    /// grid the plan was made on.
    static func syntheticWindow(plan: Flight3DTerrainPlan, grid: GridHeader = bundledGrid,
                                height: (_ row: Int, _ col: Int) -> Double?) -> Flight3DTerrainWindow {
        var heights: [Int16] = []
        heights.reserveCapacity(max(plan.readRows * plan.readCols, 0))
        for r in 0 ..< max(plan.readRows, 0) {
            for c in 0 ..< max(plan.readCols, 0) {
                let metres = height(plan.readRowStart + r, plan.readColStart + c).flatMap { $0.isNaN ? nil : $0 }
                let clamped = metres.map { min(max($0.rounded(), -32_767), 32_767) }
                heights.append(clamped.map { Int16($0) } ?? Flight3DTerrainWindow.noData)
            }
        }
        return Flight3DTerrainWindow(rowStart: plan.readRowStart, colStart: plan.readColStart, rows: plan.readRows,
                                     cols: plan.readCols, latMaxDeg: grid.latMaxDeg, lonMinDeg: grid.lonMinDeg,
                                     cellsPerDegree: grid.cellsPerDegree, heightsM: heights)
    }

    // MARK: - Airspace

    /// One feature of `airspace.json`, with the app's field names (`Aircraft/NavDatabase.swift`).
    private struct AirspaceDTO: Decodable {
        let c: String
        let n: String
        let lo: Int?
        let hi: Int?
        let bb: [Double]
        let r: [[[Double]]]
        let lr: Int?                                 // feet above ground; they REPLACE lo / hi when present
        let hr: Int?
    }

    private struct AirspaceDoc: Decodable {
        let features: [AirspaceDTO]
    }

    private struct TableEntry {
        let volume: Flight3DVolumeInput
        let minLat: Double
        let minLon: Double
        let maxLat: Double
        let maxLon: Double
    }

    /// Decoded once: the table is 1.4 MB of JSON and a dozen tests ask for it.
    private static let airspaceTable: [TableEntry]? = loadAirspaceTable()

    private static func loadAirspaceTable() -> [TableEntry]? {
        guard let ios = repoIOSDir(), let data = try? Data(contentsOf: ios.appendingPathComponent(airspacePath)) else {
            return nil
        }
        let features: [AirspaceDTO]
        if let doc = try? JSONDecoder().decode(AirspaceDoc.self, from: data) {
            features = doc.features
        } else if let bare = try? JSONDecoder().decode([AirspaceDTO].self, from: data) {
            features = bare                          // the legacy bare array the app still accepts
        } else {
            return nil
        }
        return features.enumerated().compactMap { index, dto in entry(index: index, dto: dto) }
    }

    /// The app's decode followed by `Flight3DBridge.volume(_:)`. The id is the feature's index in the file
    /// BEFORE any feature is dropped, as `Airspace.id` is.
    private static func entry(index: Int, dto: AirspaceDTO) -> TableEntry? {
        guard dto.bb.count == 4 else { return nil }
        let rings = dto.r
            .map { ring in ring.compactMap { $0.count == 2 ? F3Coord(latDeg: $0[0], lonDeg: $0[1]) : nil } }
            .filter { $0.count >= 3 }
        guard !rings.isEmpty, let cls = Flight3DAirspaceClass(rawValue: dto.c) else { return nil }
        let floor: (ft: Int?, agl: Bool) = (dto.lr ?? dto.lo, dto.lr != nil)
        let ceiling: (ft: Int?, agl: Bool) = dto.hr.map { ($0, true) } ?? (dto.hi.flatMap { $0 > 0 ? $0 : nil }, false)
        let volume = Flight3DVolumeInput(
            id: "as-\(index)", cls: cls, name: cls == .tfr ? dto.n + " (standing)" : dto.n,
            limitsText: "\(altText(ceiling.ft, agl: ceiling.agl))/\(altText(floor.ft, agl: floor.agl))",
            rings: rings, floor: limit(ft: floor.ft, agl: floor.agl), ceiling: limit(ft: ceiling.ft, agl: ceiling.agl),
            isLive: false, isUpcoming: false)
        return TableEntry(volume: volume, minLat: dto.bb[0], minLon: dto.bb[1], maxLat: dto.bb[2], maxLon: dto.bb[3])
    }

    /// `Flight3DBridge.limit(ft:agl:)`: nil is missing, 0 or less the surface, 99,999 or more unlimited; then
    /// a nil AGL flag is an unknown reference (never assumed to be sea level).
    static func limit(ft: Int?, agl: Bool?) -> Flight3DLimit {
        guard let ft else { return .missing }
        if ft <= 0 { return .surface }
        if ft >= 99_999 { return .unlimited }
        guard let agl else { return .unknownReference(ft: Double(ft)) }
        return agl ? .agl(ft: Double(ft)) : .msl(ft: Double(ft))
    }

    /// The 2D map's altitude text (`AirspaceLabelAnnotation.altText`), copied.
    static func altText(_ ft: Int?, agl: Bool = false) -> String {
        guard let ft else { return "--" }
        if ft >= 99_999 { return "UNL" }
        if ft <= 0 { return "SFC" }
        if agl { return "\(ft / 100) AGL" }
        if ft >= 18_000 { return "FL\(ft / 100)" }
        return "\(ft / 100)"
    }

    /// Every volume of the bundled table, in file order. `XCTSkip` when the table is not on this machine.
    static func allAirspace() throws -> [Flight3DVolumeInput] {
        guard let table = airspaceTable else { throw XCTSkip("the bundled airspace table is not on this machine") }
        return table.map(\.volume)
    }

    /// The volumes whose bounding box meets the box of `radiusNm` about `near`: what the bridge offers the
    /// scene builder for that centre (`NavDatabase.airspaces(intersecting:)`).
    static func airspace(near: F3Coord, radiusNm: Double) throws -> [Flight3DVolumeInput] {
        guard let table = airspaceTable else { throw XCTSkip("the bundled airspace table is not on this machine") }
        let dLat = radiusNm * Flight3DGeo.metersPerNm / Flight3DGeo.metersPerDegreeLat
        let dLon = dLat / max(cos(near.latDeg * .pi / 180), 0.01)
        return table.filter {
            $0.minLat <= near.latDeg + dLat && $0.maxLat >= near.latDeg - dLat
                && $0.minLon <= near.lonDeg + dLon && $0.maxLon >= near.lonDeg - dLon
        }.map(\.volume)
    }

    // MARK: - Scenes

    static let rainier = F3Coord(latDeg: 46.8523, lonDeg: -121.7603)
    static let aspen = F3Coord(latDeg: 39.2232, lonDeg: -106.8688)      // KASE
    static let ksun = F3Coord(latDeg: 43.5044, lonDeg: -114.2962)
    static let klax = F3Coord(latDeg: 33.9425, lonDeg: -118.4081)
    static let kjfk = F3Coord(latDeg: 40.6413, lonDeg: -73.7781)
    static let ksfo = F3Coord(latDeg: 37.6189, lonDeg: -122.3750)

    /// The instant every helper scene is ingested and composed at. Well above zero so that a test can age a
    /// contact (`reportAtS: sceneClockS - 20`) without a negative time.
    static let sceneClockS: TimeInterval = 1_000
    /// A 13-inch tablet in landscape with the map's usual chrome over and under the picture.
    static let tabletViewport = Flight3DViewport(widthPt: 1_376, heightPt: 1_032, scale: 1, topInsetPt: 96,
                                                 bottomInsetPt: 150)
    /// The margin a device fix of 15 m vertical accuracy carries (accuracy + 80 m for the grid).
    static let deviceMarginM = 95.0

    typealias ComposedScene = (engine: Flight3DEngine, frame: Flight3DFrame, labels: [Flight3DLabel])

    /// All layers on, the table loaded, no feed notes.
    static let allLayersOn = Flight3DLayers(trafficOn: true, airspaceOn: true, tfrsOn: true, airspaceTableLoaded: true,
                                            tfrsWithoutShape: 0, tfrFeedNote: nil, trafficFeedNote: nil,
                                            contactsWithoutPosition: 0)

    /// An ownship sample as the bridge would make it for a current fix at `sceneClockS`. A device receiver
    /// carries an awareness reading (margin `deviceMarginM`, terrain `terrainUnderM`); a Stratux carries
    /// none and says why, as on the device.
    static func ownship(at coord: F3Coord, altitudeFt: Double, trackDeg: Double?, groundSpeedKt: Double? = 120,
                        receiver: Flight3DReceiver = .device, terrainUnderM: Double = 0) -> Flight3DOwnshipInput {
        let altitudeM = altitudeFt * Flight3DGeo.metersPerFoot
        let reading = Flight3DAwarenessInput(altitudeMSLm: altitudeM, marginM: deviceMarginM, terrainUnderM: terrainUnderM)
        return Flight3DOwnshipInput(
            position: coord, altitudeMSLm: altitudeM, altitudeIsOld: false, trackDeg: trackDeg,
            groundSpeedKt: groundSpeedKt, fixAtS: sceneClockS, isLastKnown: false, integrity: .normal,
            receiver: receiver, awareness: receiver == .device ? reading : nil,
            awarenessMissing: receiver == .stratux ? .noAccuracy : .altitudeUntrusted)
    }

    /// The raw value of the bundled grid's cell under `coord`, metres; nil for no data or outside the grid.
    static func bundledCellM(at coord: F3Coord) throws -> Double? {
        let header = try gridHeader()
        let row = Int(((header.latMaxDeg - coord.latDeg) * header.cellsPerDegree).rounded(.down))
        let col = Int(((coord.lonDeg - header.lonMinDeg) * header.cellsPerDegree).rounded(.down))
        let one = Flight3DTerrainPlan(anchor: coord, cornerRow: row, cornerCol: col, halfRows: 0, halfCols: 0,
                                      readRowStart: row, readColStart: col, readRows: 1, readCols: 1)
        let value = try terrainWindow(plan: one).heightsM.first ?? Flight3DTerrainWindow.noData
        return value == Flight3DTerrainWindow.noData ? nil : Double(value)
    }

    /// Ingests `inputs`, builds the scene the engine asks for, adopts it and composes one frame, all at
    /// `sceneClockS`. `window` and `volumes` supply the terrain block and the airspace for the plan the engine
    /// needs; `prepare` runs on the new engine first (camera mode, range, a drag). The camera is turned to the
    /// ownship's track at once, because on the first frame no time has passed for it to ease there.
    static func composedScene(inputs: Flight3DInputs, viewport: Flight3DViewport = tabletViewport,
                              window: (Flight3DTerrainPlan) throws -> Flight3DTerrainWindow,
                              volumes: (F3Coord) throws -> [Flight3DVolumeInput],
                              prepare: (inout Flight3DEngine) -> Void = { _ in }) throws -> ComposedScene {
        var engine = Flight3DEngine()
        if let track = inputs.ownship.trackDeg { engine.camera.followedTrackDeg = track }
        prepare(&engine)
        engine.ingest(inputs, nowS: sceneClockS)
        guard let need = engine.sceneNeed(nowS: sceneClockS) else {
            throw Failure(description: "the engine asked for no scene: the inputs carry no position")
        }
        let plan = Self.plan(centre: need.centre)
        let request = Flight3DSceneRequest(epoch: need.epoch, plan: plan, volumes: try volumes(need.centre), route: [],
                                           sceneTopM: need.sceneTopM, theme: inputs.theme, signature: need.signature)
        engine.adopt(Flight3DSceneBuilder.build(request, window: try window(plan)))
        var frame = Flight3DFrame()
        var labels: [Flight3DLabel] = []
        guard engine.compose(nowS: sceneClockS, viewport: viewport, frame: &frame, labels: &labels) else {
            throw Failure(description: "compose drew nothing for a scene that was just adopted")
        }
        return (engine, frame, labels)
    }

    /// A real scene: the bundled terrain and the bundled airspace within the airspace radius of `coord`, plus
    /// `extraVolumes`, with a device receiver at 120 kt, composed once on `tabletViewport`. `XCTSkip` when
    /// the bundled data is not on this machine. For anything else (a Stratux, a stopped aircraft, a made-up
    /// grid) build the inputs with `ownship(at:...)` and call `composedScene`.
    static func scene(at coord: F3Coord, altitudeFt: Double, trackDeg: Double?, theme: Flight3DTheme = .day,
                      contacts: [Flight3DContactInput] = [],
                      extraVolumes: [Flight3DVolumeInput] = []) throws -> ComposedScene {
        let under = try bundledCellM(at: coord) ?? 0
        let own = ownship(at: coord, altitudeFt: altitudeFt, trackDeg: trackDeg, terrainUnderM: under)
        let inputs = Flight3DInputs(ownship: own, contacts: contacts, ownTail: nil, layers: allLayersOn, theme: theme,
                                    thermalSlow: false, sceneSignature: 1)
        return try composedScene(
            inputs: inputs,
            window: { try terrainWindow(plan: $0) },
            volumes: { try airspace(near: $0, radiusNm: Flight3DLimits.airspaceRadiusNm) + extraVolumes })
    }
}
