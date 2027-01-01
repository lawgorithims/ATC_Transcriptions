import XCTest
@testable import ATCTranscribe

/// What the 3D picture is coloured with and what it says about itself.
///
/// Both are safety properties here, not style. The night colours must not cost the pilot dark adaptation;
/// caution and warning must differ even where the night table makes them both red; and every sentence must
/// keep the picture advisory: no line may promise terrain avoidance, give a pole a height, or let a dead
/// feed read as an empty sky. Sentences the pilot will rely on are asserted character for character, so a
/// well-meant rewording has to change a test and be looked at.
final class Flight3DPaletteWordingTests: XCTestCase {

    private let themes: [Flight3DTheme] = [.day, .cockpit, .night]

    private let layersOn = Flight3DLayers(trafficOn: true, airspaceOn: true, tfrsOn: true, airspaceTableLoaded: true,
                                          tfrsWithoutShape: 0, tfrFeedNote: nil, trafficFeedNote: nil,
                                          contactsWithoutPosition: 0)

    private func counts(inRange: Int, shown: Int) -> Flight3DTrafficCounts {
        Flight3DTrafficCounts(inRange: inRange, shown: shown, airborne: shown, comparable: shown)
    }

    private func line(_ layers: Flight3DLayers, inRange: Int = 0, shown: Int = 0, volumesShown: Int = 0,
                      volumesRequested: Int = 0, dropped: Int = 0) -> String {
        Flight3DWording.layerLine(layers: layers, traffic: counts(inRange: inRange, shown: shown),
                                  volumesShown: volumesShown, volumesRequested: volumesRequested,
                                  droppedLineSegments: dropped)
    }

    private func label(_ form: Flight3DContactForm, name: String? = "N123AB", tag: String? = nil, rate: Double? = nil,
                       age: Double = 0) -> String {
        Flight3DWording.trafficLabel(name: name, id: "a1b2c3", form: form, altitudeTag: tag, verticalRateFpm: rate, ageS: age)
    }

    private var everyAwarenessOff: [Flight3DAwarenessOff] {
        (0 ..< 16).compactMap { Flight3DAwarenessOff(rawValue: $0) }
    }

    // MARK: Palette

    func testNightPaletteObeysNightRule() {
        let night = Flight3DPalette.make(.night)
        XCTAssertEqual(night.allColors.count, 22, "ten stored colours, three ownship states, nine airspace classes")
        for (i, c) in night.allColors.enumerated() {
            XCTAssertTrue(Flight3DPalette.passesNightRule(c), "night colour \(i) breaks r >= g, r >= b, b <= 0.40: \(c)")
        }
        for step in 0 ..< 50 {
            let h = -500 + Double(step) * 110
            let tint = night.terrainTint(heightM: h)
            XCTAssertTrue(Flight3DPalette.passesNightRule(tint), "night tint at \(h) m")
            XCTAssertEqual(tint.g, 0)
            XCTAssertEqual(tint.b, 0)
            XCTAssertEqual(tint.a, 1)
        }
        XCTAssertEqual(night.terrainTint(heightM: 0).r, 0.07, accuracy: 1e-6)
        XCTAssertEqual(night.terrainTint(heightM: 2_000).r, 0.17, accuracy: 1e-6)
        XCTAssertEqual(night.terrainTint(heightM: 9_000).r, 0.27, accuracy: 1e-6, "the ramp is held above 4,000 m")
        XCTAssertGreaterThan(night.terrainTint(heightM: 3_000).r, night.terrainTint(heightM: 500).r, "relief still reads at night")

        XCTAssertFalse(Flight3DPalette.passesNightRule(Flight3DPalette.make(.day).sky), "the rule has teeth: the day sky fails it")
        XCTAssertFalse(Flight3DPalette.passesNightRule(Flight3DColor(r: 0.9, g: 0.2, b: 0.45, a: 1)), "blue over 0.40 fails")
        XCTAssertTrue(Flight3DPalette.passesNightRule(Flight3DColor(r: 0.9, g: 0.9, b: 0.40, a: 1)))
    }

    func testSkyIsNotBlueDominant() {
        for theme in themes {
            let sky = Flight3DPalette.make(theme).sky
            XCTAssertLessThanOrEqual(sky.b - sky.r, 0.12, "\(theme) sky is a haze to fade into, not a blue to read as water or airspace")
            XCTAssertEqual(sky.a, 1)
        }
        XCTAssertEqual(Flight3DPalette.make(.day).sky, Flight3DColor(hex: 0xC9D6E0, alpha: 1))
        XCTAssertEqual(Flight3DPalette.make(.cockpit).sky, Flight3DColor(hex: 0x0E151C, alpha: 1))
        XCTAssertEqual(Flight3DPalette.make(.night).sky, Flight3DColor(r: 0, g: 0, b: 0, a: 1))
    }

    func testCautionAndWarningDifferInEveryTheme() {
        for theme in themes {
            let p = Flight3DPalette.make(theme)
            let apart = max(abs(p.caution.r - p.warning.r), abs(p.caution.g - p.warning.g), abs(p.caution.b - p.warning.b))
            XCTAssertGreaterThan(apart, 0.3, "\(theme): caution and warning must not be one colour")
            XCTAssertEqual(p.cautionHatchLow, 0.35, "\(theme): caution is hatched, so the two also differ in PATTERN")
            XCTAssertEqual(p.theme, theme)
            XCTAssertNotEqual(p.ownship(.normal), p.ownship(.caution))
            XCTAssertNotEqual(p.ownship(.caution), p.ownship(.warning))
        }
    }

    func testSafetyRankMatchesTwoDOrder() {
        let byRank = Flight3DAirspaceClass.allCases.sorted { $0.safetyRank < $1.safetyRank }
        XCTAssertEqual(byRank, [.tfr, .p, .r, .b, .c, .w, .moa, .a, .d])
        XCTAssertEqual(byRank.map(\.safetyRank), Array(0 ... 8), "ranks are 0...8 with none shared")
        XCTAssertEqual(Flight3DAirspaceClass.allCases.filter(\.isSafetyGroup).sorted { $0.safetyRank < $1.safetyRank }, [.tfr, .p, .r])
        XCTAssertEqual(Set(Flight3DAirspaceClass.allCases.filter(\.isOutlineOnly)), [.w, .a, .moa])
        XCTAssertEqual(Flight3DAirspaceClass.allCases.map(\.rawValue).sorted(), ["A", "B", "C", "D", "MOA", "P", "R", "TFR", "W"],
                       "raw values are the class strings of the bundled table")
    }

    func testPaletteTablesMatchTheSpecifiedValues() {
        let day = Flight3DPalette.make(.day), cockpit = Flight3DPalette.make(.cockpit), night = Flight3DPalette.make(.night)
        XCTAssertEqual(day.airspace(.b), Flight3DColor(r: 0.18, g: 0.44, b: 0.93, a: 1))
        XCTAssertEqual(day.airspace(.d), day.airspace(.b), "B and D share the chart's blue")
        XCTAssertEqual(day.airspace(.tfr), Flight3DColor(r: 0.97, g: 0.08, b: 0.20, a: 1))
        XCTAssertEqual(day.airspace(.moa), Flight3DColor(r: 0.56, g: 0.22, b: 0.78, a: 1))
        for cls in Flight3DAirspaceClass.allCases {
            XCTAssertEqual(cockpit.airspace(cls), day.airspace(cls), "the cockpit theme keeps the chart's class colours")
        }
        XCTAssertEqual(night.airspace(.b), Flight3DColor(hex: 0x8A4A26, alpha: 1))
        XCTAssertEqual(night.airspace(.c), Flight3DColor(hex: 0xB04058, alpha: 1))
        XCTAssertEqual(night.airspace(.tfr), Flight3DColor(hex: 0xFF3B30, alpha: 1))
        XCTAssertEqual(night.airspace(.r), Flight3DColor(hex: 0xD0392A, alpha: 1))
        XCTAssertEqual(night.airspace(.p), Flight3DColor(hex: 0x8F1010, alpha: 1))
        XCTAssertEqual(night.airspace(.w), Flight3DColor(hex: 0xC85A30, alpha: 1))
        XCTAssertEqual(night.airspace(.a), Flight3DColor(hex: 0xA0701F, alpha: 1))
        XCTAssertEqual(night.airspace(.moa), Flight3DColor(hex: 0x7E4A62, alpha: 1))
        XCTAssertEqual(day.traffic, Flight3DColor(hex: 0xFF9500, alpha: 1))
        XCTAssertEqual(night.traffic, Flight3DColor(hex: 0xE06018, alpha: 1))
        XCTAssertEqual(day.route, Flight3DColor(hex: 0xF23D9E, alpha: 1))
        XCTAssertEqual(night.route, Flight3DColor(hex: 0xFF5A3C, alpha: 1))
        XCTAssertEqual(day.ownship(.normal), Flight3DColor(r: 0.20, g: 0.55, b: 1.00, a: 1))
        XCTAssertEqual(night.ownship(.normal), Flight3DColor(r: 0.95, g: 0.55, b: 0.35, a: 1))

        XCTAssertEqual(day.terrainTint(heightM: 0), Flight3DColor(r: 0.36, g: 0.47, b: 0.38, a: 1))
        XCTAssertEqual(day.terrainTint(heightM: -50), day.terrainTint(heightM: 0), "held flat below the first stop")
        XCTAssertEqual(day.terrainTint(heightM: 4_000), Flight3DColor(r: 0.93, g: 0.93, b: 0.94, a: 1))
        XCTAssertEqual(day.terrainTint(heightM: 6_000), day.terrainTint(heightM: 4_000))
        let mid = day.terrainTint(heightM: 600)
        XCTAssertEqual(mid.r, 0.52, accuracy: 1e-6, "linear between the 300 m and 900 m stops")
        XCTAssertEqual(mid.g, 0.55, accuracy: 1e-6)
        XCTAssertEqual(mid.b, 0.35, accuracy: 1e-6)
        let dark = cockpit.terrainTint(heightM: 900)
        XCTAssertEqual(dark.r, 0.62 * 0.62, accuracy: 1e-6, "the cockpit tint is the day tint x 0.62")
        XCTAssertEqual(dark.g, 0.58 * 0.62, accuracy: 1e-6)
        XCTAssertEqual(day.terrainTint(heightM: .nan), day.terrainTint(heightM: 0), "a no-data corner is tinted, never trapped on")
    }

    // MARK: Wording

    func testCaptionsVerbatim() {
        XCTAssertEqual(Flight3DWording.advisoryCaption,
                       "Advisory picture. Terrain is a 1 NM surface model with no obstacles. Not terrain avoidance.")
        XCTAssertEqual(Flight3DWording.attitudeCaption, "Attitude estimated from GPS track. Not an attitude indicator.")
    }

    func testAwarenessOffSentencesVerbatim() {
        XCTAssertEqual(everyAwarenessOff.count, 7)
        XCTAssertEqual(Flight3DWording.awarenessOff(.onGround), "Terrain colouring off on the ground.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.belowModel), "Terrain colouring off: you are below the terrain model.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.noAccuracy), "Terrain colouring off: this receiver gives no altitude accuracy.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.noAltitude), "Terrain colouring off: no current GPS altitude.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.altitudeUntrusted), "Terrain colouring off: altitude not trusted.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.sourcesDisagree), "Terrain colouring off: altitude sources disagree.")
        XCTAssertEqual(Flight3DWording.awarenessOff(.noTerrain), Flight3DWording.noTerrain)
        XCTAssertEqual(Set(everyAwarenessOff.map(Flight3DWording.awarenessOff)).count, 7, "each reason has its own sentence")
    }

    func testNoBannedWordInAnyWording() {
        // The four words are not repeated here: no string literal in the feature may carry one, tests included.
        XCTAssertEqual(Flight3DWording.bannedWords.count, 4)
        XCTAssertFalse(Flight3DWording.bannedWords.contains(where: \.isEmpty), "an empty word would match every sentence")
        var said: [String] = [
            Flight3DWording.title, Flight3DWording.advisoryCaption, Flight3DWording.attitudeCaption, Flight3DWording.hot,
            Flight3DWording.slowed, Flight3DWording.notUpdating, Flight3DWording.waiting, Flight3DWording.preparing,
            Flight3DWording.cannotStart, Flight3DWording.closedForChart, Flight3DWording.closedForEmergency,
            Flight3DWording.tagSurface, Flight3DWording.tagBelowModel, Flight3DWording.tagNoAltitude, Flight3DWording.ownEcho,
            Flight3DWording.lowNote, Flight3DWording.poles, Flight3DWording.terrainEdge, Flight3DWording.noTerrain,
            Flight3DStatus.initial.layerLine, Flight3DStatus.initial.summary,
        ]
        said += everyAwarenessOff.map(Flight3DWording.awarenessOff)
        said += Flight3DWording.infoParagraphs(terrainAdvisory: nil, bankSynthesised: true)
        said += [Flight3DCover.none, .waitingForPosition, .preparing, .notUpdating].compactMap(Flight3DWording.cover)
        var layers = layersOn
        said.append(line(layers, inRange: 70, shown: 64, volumesShown: 96, volumesRequested: 120, dropped: 12))
        layers.tfrsWithoutShape = 3
        layers.contactsWithoutPosition = 2
        said.append(line(layers))
        layers = Flight3DLayers(trafficOn: false, airspaceOn: false, tfrsOn: false, airspaceTableLoaded: false,
                                tfrsWithoutShape: 0, tfrFeedNote: nil, trafficFeedNote: nil, contactsWithoutPosition: 0)
        said.append(line(layers))
        for form in [Flight3DContactForm.symbol, .hollowSymbol, .groundDisc, .pole, .ownEcho] {
            said.append(label(form, tag: "+20", rate: 900, age: 31))
        }
        XCTAssertGreaterThan(said.count, 45)
        for sentence in said {
            XCTAssertFalse(sentence.isEmpty)
            for word in Flight3DWording.bannedWords {
                XCTAssertFalse(sentence.lowercased().contains(word.lowercased()), "\"\(sentence)\" says \"\(word)\"")
            }
        }
    }

    func testInfoSheetStatesWhatBundledDataOmits() {
        let sheet = Flight3DWording.infoParagraphs(terrainAdvisory: nil, bankSynthesised: true).joined(separator: "\n")
        for fact in ["no Class A or E", "Mode C veil", "SFRA", "activity times"] {
            XCTAssertTrue(sheet.contains(fact), "the info sheet must say the bundled airspace has \(fact)")
        }
        for fact in ["Narrow valleys are filled in", "Water is not in the data", "The horizon is not curved",
                     "barometric altitudes", "A pole is traffic whose height cannot be compared with yours",
                     "It can be at any height, including yours", "(standing)", "Dashed TFRs are not yet in effect",
                     "with a question mark", "260 ft for the grid", Flight3DWording.lowNote] {
            XCTAssertTrue(sheet.contains(fact), "a fact was dropped from the info sheet: \(fact)")
        }
    }

    func testInfoSheetPrintsTerrainAdvisoryVerbatim() {
        let advisory = "Surface model (includes vegetation/buildings), max-aggregated. Situational awareness only \u{2014} NOT a terrain-avoidance database."
        let with = Flight3DWording.infoParagraphs(terrainAdvisory: advisory, bankSynthesised: true)
        XCTAssertEqual(with.count, 11)
        XCTAssertEqual(with[0], Flight3DWording.advisoryCaption, "the advisory caption leads")
        XCTAssertEqual(with[2], advisory, "the grid's own advisory is its own paragraph, character for character")
        XCTAssertEqual(with.last, Flight3DWording.attitudeCaption)

        let without = Flight3DWording.infoParagraphs(terrainAdvisory: nil, bankSynthesised: true)
        XCTAssertEqual(without.count, 10)
        XCTAssertFalse(without.contains(advisory))
        XCTAssertEqual(without, with.filter { $0 != advisory }, "nothing else moves when the grid gives no advisory")

        let level = Flight3DWording.infoParagraphs(terrainAdvisory: advisory, bankSynthesised: false)
        XCTAssertEqual(level.count, 10)
        XCTAssertFalse(level.contains(Flight3DWording.attitudeCaption), "no attitude caption when bank is not synthesised")
        XCTAssertTrue(with[3].hasPrefix("Colours: hatched amber is terrain within 1,000 ft below you, solid red within 100 ft below you or higher"))
        XCTAssertTrue(with[3].hasSuffix(Flight3DWording.lowNote))
    }

    func testLayerLineNeverEmptyAndNamesEveryOffLayer() {
        XCTAssertEqual(line(layersOn, inRange: 6, shown: 6, volumesShown: 12, volumesRequested: 12), "Traffic 6 · Airspace 12")
        let allOff = Flight3DLayers(trafficOn: false, airspaceOn: false, tfrsOn: false, airspaceTableLoaded: true,
                                    tfrsWithoutShape: 2, tfrFeedNote: "TFRs updated 40 min ago", trafficFeedNote: nil,
                                    contactsWithoutPosition: 0)
        XCTAssertEqual(line(allOff, volumesShown: 0, volumesRequested: 0), "Traffic off · Airspace off · TFRs off",
                       "a layer that is off says so and nothing more")

        for mask in 0 ..< 16 {
            let layers = Flight3DLayers(trafficOn: mask & 1 != 0, airspaceOn: mask & 2 != 0, tfrsOn: mask & 4 != 0,
                                        airspaceTableLoaded: mask & 8 != 0, tfrsWithoutShape: 0, tfrFeedNote: nil,
                                        trafficFeedNote: nil, contactsWithoutPosition: 0)
            let text = line(layers)
            XCTAssertFalse(text.isEmpty)
            XCTAssertEqual(text.contains("Traffic off"), !layers.trafficOn)
            XCTAssertEqual(text.contains("TFRs off"), !layers.tfrsOn)
            XCTAssertEqual(text.contains("Airspace table failed to load"), !layers.airspaceTableLoaded)
            XCTAssertEqual(text.contains("Airspace off"), layers.airspaceTableLoaded && !layers.airspaceOn)
            XCTAssertTrue(text.contains("Traffic") && text.contains("Airspace"), "traffic and airspace are always named: \(text)")
        }

        XCTAssertEqual(line(layersOn, inRange: 70, shown: 64), "Traffic 64 of 70 · Airspace 0")
        XCTAssertEqual(line(layersOn, volumesShown: 96, volumesRequested: 120), "Traffic 0 · Showing 96 of 120 airspace areas")
        XCTAssertEqual(line(layersOn, dropped: 12), "Traffic 0 · Airspace 0 · 12 lines not drawn")
        XCTAssertEqual(line(layersOn, dropped: 1), "Traffic 0 · Airspace 0 · 1 line not drawn")

        var loading = layersOn
        loading.trafficFeedNote = "Loading traffic…"
        XCTAssertEqual(line(loading), "Loading traffic… · Airspace 0", "a feed that has not answered is not an empty sky")
        XCTAssertFalse(line(loading).contains("Traffic 0"))
        XCTAssertEqual(line(loading, inRange: 3, shown: 3), "Traffic 3 · Loading traffic… · Airspace 0",
                       "contacts in range are counted whatever the feed says")
        XCTAssertEqual(line(layersOn), "Traffic 0 · Airspace 0", "no note: the feed vouches for an empty sky")

        var partial = layersOn
        partial.contactsWithoutPosition = 2
        XCTAssertEqual(line(partial, inRange: 4, shown: 4), "Traffic 4 · 2 without position · Airspace 0")

        var tfrs = layersOn
        tfrs.tfrsWithoutShape = 1
        XCTAssertEqual(line(tfrs), "Traffic 0 · Airspace 0 · 1 TFR has no shape and is not drawn")
        tfrs.tfrsWithoutShape = 3
        tfrs.tfrFeedNote = "TFRs updated 40 min ago"
        XCTAssertEqual(line(tfrs), "Traffic 0 · Airspace 0 · 3 TFRs have no shape and are not drawn · TFRs updated 40 min ago")

        var noTable = layersOn
        noTable.airspaceTableLoaded = false
        XCTAssertEqual(line(noTable, volumesShown: 2, volumesRequested: 2), "Traffic 0 · Airspace table failed to load")
    }

    func testTrafficLabelForms() {
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "+20"), "UAL1187 +20")
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "+20", rate: 800), "UAL1187 +20 ↑")
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "-5", rate: -800), "UAL1187 -5 ↓")
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "0", rate: 499), "UAL1187 0", "under 500 ft/min is level")
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "0", rate: 500), "UAL1187 0 ↑")
        XCTAssertEqual(label(.symbol, name: nil, tag: "-70"), "a1b2c3 -70", "no name: the ICAO hex")
        XCTAssertEqual(label(.symbol, name: "", tag: "-70"), "a1b2c3 -70")
        XCTAssertEqual(label(.symbol, name: "UAL1187", tag: "+20", age: 40), "UAL1187 +20", "a filled symbol is a current report and carries no age")

        XCTAssertEqual(label(.hollowSymbol, name: "UAL1187", tag: "+20", age: 15), "UAL1187 +20 old 15 s")
        XCTAssertEqual(label(.hollowSymbol, name: "UAL1187", tag: "+20", rate: -900, age: 19.9), "UAL1187 +20 ↓ old 15 s")
        XCTAssertEqual(label(.hollowSymbol, name: "UAL1187", tag: "+20", age: 20), "UAL1187 +20 old 20 s")
        XCTAssertEqual(label(.hollowSymbol, name: "UAL1187", tag: "+20", age: 59.9), "UAL1187 +20 old 55 s")

        XCTAssertEqual(label(.groundDisc), "N123AB GND")
        XCTAssertEqual(label(.groundDisc, age: 14.9), "N123AB GND", "younger than the hollow threshold carries no age")
        XCTAssertEqual(label(.groundDisc, age: 32), "N123AB GND old 30 s")
        XCTAssertEqual(label(.pole), "N123AB")
        XCTAssertEqual(label(.pole, age: 17), "N123AB old 15 s")
        XCTAssertEqual(label(.pole, age: -3), "N123AB", "a report stamped ahead of the clock is new, not old")
        XCTAssertEqual(label(.hollowSymbol, name: "UAL1187", tag: "+20", age: -3), "UAL1187 +20")
        XCTAssertEqual(label(.ownEcho, tag: "+1", rate: 900, age: 40), "OWN?")
        XCTAssertEqual(label(.ownEcho), Flight3DWording.ownEcho)

        // Whatever is passed, a pole or a ground disc shows nothing between its name and its age that could
        // be read as a height: no digit, no sign, no question mark.
        for form in [Flight3DContactForm.pole, .groundDisc] {
            for age in [0.0, 17, 45] {
                let text = label(form, name: "CESSNA", tag: "+20", rate: 1_200, age: age)
                let beforeAge = text.components(separatedBy: " old ").first ?? text
                XCTAssertFalse(beforeAge.contains { $0.isNumber || $0 == "+" || $0 == "-" || $0 == "?" }, "\(text)")
                XCTAssertFalse(text.contains("↑") || text.contains("↓"), "nor a trend: \(text)")
                XCTAssertEqual(text.contains(" old "), age >= 15)
            }
        }
    }

    func testCoverWordingAndInitialStatus() {
        XCTAssertNil(Flight3DWording.cover(.none))
        XCTAssertEqual(Flight3DWording.cover(.waitingForPosition), "Waiting for a GPS position")
        XCTAssertEqual(Flight3DWording.cover(.preparing), "Preparing terrain")
        XCTAssertEqual(Flight3DWording.cover(.notUpdating), "Picture not updating")

        let initial = Flight3DStatus.initial
        XCTAssertEqual(initial.cover, .waitingForPosition)
        XCTAssertEqual(initial.layerLine, "Waiting for a GPS position", "before any input the line claims nothing about any layer")
        XCTAssertTrue(initial.chips.isEmpty)
        XCTAssertNil(initial.ownshipTag)
        XCTAssertEqual(initial.showsAttitudeCaption, Flight3DLimits.synthesiseBank)
        XCTAssertEqual(initial.summary, "contacts=0 volumes=0 awareness=off cover=waitingForPosition lines-dropped=0")
    }

    func testOwnshipTagsAreStateWordsNeverANumber() {
        for tag in [Flight3DWording.tagSurface, Flight3DWording.tagBelowModel, Flight3DWording.tagNoAltitude] {
            XCTAssertFalse(tag.contains { $0.isNumber }, "an ownship tag never shows a figure that could be read as an altitude: \(tag)")
        }
        XCTAssertEqual(Flight3DWording.tagSurface, "SFC")
        XCTAssertEqual(Flight3DWording.tagBelowModel, "Below the terrain model")
        XCTAssertEqual(Flight3DWording.tagNoAltitude, "No GPS altitude")
        XCTAssertEqual(Flight3DWording.hot, "3D view is off while the device is hot.")
        XCTAssertEqual(Flight3DWording.poles, "Traffic heights unknown: shown as poles. A pole can be at any height, including yours.")
        XCTAssertEqual(Flight3DWording.noTerrain, "No terrain data here. Airspace and traffic are still shown.")
    }
}
