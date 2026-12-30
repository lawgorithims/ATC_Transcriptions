import XCTest
@testable import ATCTranscribe

/// The FAA's Inoperative Components or Visual Aids Table, transcribed section by section from the U.S. Terminal
/// Procedures front matter (page dated 25051; identical in the 2609, 2612, 2613 and 2701 books), and the plate
/// notes that override it.
final class AuditMinimaTableTests: XCTestCase {

    private typealias Vis = PlateMinima.Visibility
    private typealias Part = MinimaSolver.InopComponent

    private func result(_ parts: Set<Part>, _ kind: PlateMinima.Kind, _ cat: PlateMinima.Category,
                        _ vis: Vis) -> Vis? {
        InopTable.apply(inoperative: parts, kind: kind, category: cat, visibility: vis).visibility
    }

    /// (1) ILS, PAR, LPV, GLS minima: all ALS types except ODALS, increase ¼ mile.
    func testSectionOne() {
        for kind in [PlateMinima.Kind.ils, .lpv, .gls] {
            for cat in [PlateMinima.Category.a, .b, .c, .d] {
                for part in [Part.approachLights, .shortApproachLights] {
                    XCTAssertEqual(result([part], kind, cat, .sm(0, 1, 2)), .sm(0, 3, 4))
                    XCTAssertEqual(result([part], kind, cat, .sm(0, 3, 4)), .sm(1))
                    XCTAssertEqual(result([part], kind, cat, .sm(1)), .sm(1, 1, 4))
                    XCTAssertEqual(result([part], kind, cat, .rvrFt(2_400)), .sm(0, 3, 4))
                    XCTAssertEqual(result([part], kind, cat, .rvrFt(4_000)), .sm(1))
                }
            }
        }
    }

    /// (2) ILS, LPV, GLS at RVR 1800/2000/2200: lights to RVR 4000, or 4500 for the two higher values; TDZL or
    /// RCLS to RVR 2400; RVR to ½ mile.
    func testSectionTwo() {
        for kind in [PlateMinima.Kind.ils, .lpv, .gls] {
            for (published, lights) in [(1_800, 4_000), (2_000, 4_500), (2_200, 4_500)] {
                XCTAssertEqual(result([.approachLights], kind, .c, .rvrFt(published)), .rvrFt(lights))
                XCTAssertEqual(result([.touchdownZoneAndCenterline], kind, .c, .rvrFt(published)), .rvrFt(2_400))
                XCTAssertEqual(result([.rvrReadout], kind, .c, .rvrFt(published)), .sm(0, 1, 2))
            }
            XCTAssertEqual(result([.touchdownZoneAndCenterline], kind, .c, .rvrFt(2_400)), .rvrFt(2_400))
        }
    }

    /// (3) All approach types and all lines other than (1) and (2): long systems ½ mile, short systems ¼ mile.
    func testSectionThree() {
        for kind in [PlateMinima.Kind.localizer, .lnav, .baroVNAV, .lp, .vor, .ndb, .gps, .rnpAR] {
            for cat in [PlateMinima.Category.a, .b, .c, .d] {
                XCTAssertEqual(result([.approachLights], kind, cat, .sm(0, 1, 2)), .sm(1))
                XCTAssertEqual(result([.shortApproachLights], kind, cat, .sm(0, 1, 2)), .sm(0, 3, 4))
                XCTAssertEqual(result([.approachLights], kind, cat, .rvrFt(5_000)), .sm(1, 1, 2))
                XCTAssertEqual(result([.touchdownZoneAndCenterline], kind, cat, .rvrFt(2_400)), .rvrFt(2_400))
            }
        }
    }

    /// (4) Sidestep, Categories C and D: ½ mile. The table does not say what A and B take, so neither does the app.
    func testSectionFour() {
        XCTAssertEqual(result([.approachLights], .sidestep, .c, .sm(1)), .sm(1, 1, 2))
        XCTAssertEqual(result([.approachLights], .sidestep, .d, .sm(1)), .sm(1, 1, 2))
        XCTAssertNil(result([.approachLights], .sidestep, .a, .sm(1)))
        XCTAssertNil(result([.shortApproachLights], .sidestep, .c, .sm(1)))
    }

    /// (5) ODALS, all lines: ¼ mile for A and B, ⅛ mile for C and D.
    func testSectionFive() {
        for kind in [PlateMinima.Kind.ils, .lpv, .localizer, .lnav, .baroVNAV, .vor, .sidestep] {
            XCTAssertEqual(result([.odals], kind, .a, .sm(1)), .sm(1, 1, 4))
            XCTAssertEqual(result([.odals], kind, .b, .sm(1)), .sm(1, 1, 4))
            XCTAssertEqual(result([.odals], kind, .c, .sm(1)), .sm(1, 1, 8))
            XCTAssertEqual(result([.odals], kind, .d, .sm(1)), .sm(1, 1, 8))
        }
    }

    /// `Each minimum is raised to the highest minimum required by any single component`, not to their sum.
    func testSeveralFailuresTakeTheHighestSingleIncrease() {
        XCTAssertEqual(result([.approachLights, .touchdownZoneAndCenterline], .ils, .a, .rvrFt(1_800)), .rvrFt(4_000))
        XCTAssertEqual(result([.approachLights, .odals], .lnav, .a, .sm(1)), .sm(1, 1, 2))
        XCTAssertEqual(result([.approachLights, .rvrReadout], .ils, .a, .rvrFt(1_800)), .sm(0, 3, 4))
    }

    /// Outside the table: circling is unchanged, and Category E and the lines below RVR 1800 get no figure.
    func testWhatTheTableDoesNotCover() {
        let circling = InopTable.apply(inoperative: [.approachLights], kind: .circling, category: .c, visibility: .sm(1))
        XCTAssertEqual(circling.visibility, .sm(1))
        XCTAssertNotNil(circling.uncomputed)
        for (kind, cat, vis) in [(PlateMinima.Kind.ils, PlateMinima.Category.e, Vis.rvrFt(2_400)), (.ils, .a, .rvrFt(1_200))] {
            let o = InopTable.apply(inoperative: [.approachLights], kind: kind, category: cat, visibility: vis)
            XCTAssertNil(o.visibility)
            XCTAssertTrue(o.uncomputed?.contains("Use the plate") ?? false)
        }
    }

    /// Comparable values of RVR and visibility, same front matter, every printed row, and a value between rows
    /// taking the next higher one.
    func testComparableValues() {
        let table: [(Int, Vis)] = [(1_200, .sm(0, 1, 4)), (1_600, .sm(0, 1, 4)), (1_800, .sm(0, 1, 2)), (2_000, .sm(0, 1, 2)),
                                   (2_200, .sm(0, 1, 2)), (2_400, .sm(0, 1, 2)), (2_600, .sm(0, 1, 2)), (3_000, .sm(0, 5, 8)),
                                   (3_200, .sm(0, 5, 8)), (3_500, .sm(0, 5, 8)), (4_000, .sm(0, 3, 4)), (4_500, .sm(0, 7, 8)),
                                   (5_000, .sm(1)), (5_500, .sm(1)), (6_000, .sm(1, 1, 4)), (4_800, .sm(1))]
        for (rvr, vis) in table { XCTAssertEqual(InopTable.statuteEquivalent(.rvrFt(rvr)), vis, "RVR \(rvr)") }
        XCTAssertNil(InopTable.statuteEquivalent(.rvrFt(7_000)))
    }

    // MARK: remote altimeter

    private func plate(_ rows: [(PlateMinima.Kind, Int, Vis)], notes: String) -> PlateMinima {
        let built = rows.enumerated().map { i, r in
            PlateMinima.Row(label: r.0.shortLabel, kind: r.0,
                            values: [.a: .init(altitudeFtMSL: r.1, visibility: r.2, heightAboveFt: r.1 - 700, ceilingFt: nil,
                                               isNA: false, rawText: "x")],
                            hasInopAsterisk: false, pageY: Double(500 + i * 10))
        }
        return PlateMinima(airport: "KTST", approachName: "TEST", rows: built, conditionals: [],
                           notes: PlateNoteParser.notes(inText: notes), amendment: nil, cycle: "2613")
    }

    private func solve(_ m: PlateMinima, _ kind: PlateMinima.Kind, remote: Bool = false,
                       inop: Set<Part> = []) -> MinimaSolver.Solution? {
        MinimaSolver.solve(m, request: .init(kind: kind, inoperative: inop, remoteAltimeter: remote))
    }

    /// 00250IL9: the DA figure is printed first, and used to be added to the MDA.
    func testDAAndMDAEachTakeTheirOwnIncrease() {
        let m = plate([(.ils, 900, .rvrFt(2_400)), (.localizer, 1_100, .rvrFt(2_400)), (.circling, 1_200, .sm(1))],
                      notes: "When local altimeter setting not received, use Iowa City altimeter setting and increase all DA 64 feet "
                        + "and all MDA 80 feet; increase S-LOC Cat D visibility to RVR 6000.")
        let ils = solve(m, .ils, remote: true), loc = solve(m, .localizer, remote: true), circling = solve(m, .circling, remote: true)
        XCTAssertEqual(ils?.altitudeFtMSL, 964)
        XCTAssertEqual(ils?.visibility, .rvrFt(2_400), "the note raises the localizer's visibility only")
        XCTAssertEqual(ils?.heightAboveFt, 264, "the height goes up with the altitude")
        XCTAssertEqual(loc?.altitudeFtMSL, 1_180)
        XCTAssertNil(loc?.visibility)
        XCTAssertTrue(loc?.advisories.contains { $0.contains("RVR 6000") } ?? false)
        XCTAssertEqual(circling?.altitudeFtMSL, 1_280)
        XCTAssertEqual(circling?.visibility, .sm(1))
        XCTAssertEqual(solve(m, .ils)?.altitudeFtMSL, 900, "nothing changes until the pilot says so")
    }

    /// 05024R7, as PDFKit returns it: `DA to` a figure, one per line, and the missed-approach box in the middle.
    func testDecisionAltitudesGivenAsNewFigures() {
        let m = plate([(.lpv, 1_100, .sm(1)), (.baroVNAV, 1_240, .sm(1)), (.lnav, 1_300, .sm(1))],
                      notes: "When local altimeter setting not received, use A MISSED APPROACH: Lexington altimeter setting and increase "
                        + "LPV DA to 1149 feet and LNAV/VNAV DA to 1293 feet; increase all MDAs 80 feet, LNAV visibility Cats 1 1 C and D 8 mile.")
        XCTAssertEqual(solve(m, .lpv, remote: true)?.altitudeFtMSL, 1_149)
        XCTAssertEqual(solve(m, .baroVNAV, remote: true)?.altitudeFtMSL, 1_293)
        XCTAssertEqual(solve(m, .lnav, remote: true)?.altitudeFtMSL, 1_380)
        XCTAssertNil(solve(m, .lnav, remote: true)?.visibility)
        XCTAssertEqual(solve(m, .lpv, remote: true)?.visibility, .sm(1))
    }

    /// A figure the note does not plainly give is never filled in from its neighbor.
    func testUnreadFiguresAreWithheld() {
        let lines: [(PlateMinima.Kind, Int, Vis)] = [(.ils, 900, .sm(1)), (.localizer, 1_100, .sm(1))]
        let lead = "When local altimeter setting not received, use Alma altimeter setting and increase "
        for (note, kind) in [("all MDA 80 feet.", PlateMinima.Kind.ils),                          // no DA figure
                             ("all DA 64 feet and all MDAs 1 20 feet.", .localizer),              // a stray digit before the figure
                             ("DA MALSR MISSED APPROACH: A 69 feet and all MDAs 80 feet.", .ils), // cut by the next box
                             ("DA to 850 feet and all MDA 80 feet.", .ils),                       // below the published DA
                             ("all DA 64 feet and all MDA 80 feet except S-LOC MDA 100 feet.", .localizer)] {
            let s = solve(plate(lines, notes: lead + note), kind, remote: true)
            XCTAssertNil(s?.altitudeFtMSL, note)
            XCTAssertNil(s?.heightAboveFt, note)
            XCTAssertNil(s?.notAuthorised, note)
            XCTAssertTrue(s?.advisories.contains { $0.hasPrefix("Use the plate for altitude") } ?? false, note)
        }
    }

    func testVisibilityWithNoLineNamedFollowsItsAltitude() {
        let m = plate([(.lpv, 2_000, .sm(1)), (.baroVNAV, 2_100, .sm(1)), (.lnav, 2_300, .sm(1))],
                      notes: "When local altimeter setting not received, use Wink altimeter setting: increase LPV DA to 2059 feet and all "
                        + "visibilities 1 8 SM; increase LNAV/VNAV DA to 2150 feet; increase all MDAs 60 feet.")
        XCTAssertNil(solve(m, .lpv, remote: true)?.visibility)
        XCTAssertEqual(solve(m, .baroVNAV, remote: true)?.visibility, .sm(1))
        XCTAssertEqual(solve(m, .lnav, remote: true)?.visibility, .sm(1))
    }

    func testProcedureNotAuthorizedWithoutTheLocalSetting() {
        let m = plate([(.lnav, 2_300, .sm(1))], notes: "When local altimeter setting not received, procedure NA. DME/DME RNP-0.3 NA.")
        XCTAssertNil(solve(m, .lnav)?.notAuthorised)
        XCTAssertNotNil(solve(m, .lnav, remote: true)?.notAuthorised)
    }

    // MARK: notes that override the table

    /// The table is `to be used unless amended by notes on the approach chart`, and only for the lines they name.
    func testPlateInoperativeNoteOverridesTheTableForItsLines() {
        let m = plate([(.lpv, 900, .sm(0, 1, 2)), (.lnav, 1_100, .sm(1))],
                      notes: "For inop ALS, increase LNAV Cat C/D visibility to 1 3 8 SM. VDP NA.")
        XCTAssertEqual(solve(m, .lpv, inop: [.approachLights])?.visibility, .sm(0, 3, 4))
        let lnav = solve(m, .lnav, inop: [.approachLights])
        XCTAssertNil(lnav?.visibility)
        XCTAssertEqual(lnav?.altitudeFtMSL, 1_100)
        XCTAssertTrue(lnav?.advisories.contains { $0.contains("For inop ALS") } ?? false)
        XCTAssertEqual(solve(m, .lnav)?.visibility, .sm(1))
    }

    func testInopTableDoesNotApplyWithNoLineNamedCoversEveryLine() {
        let m = plate([(.lpv, 900, .sm(0, 1, 2))], notes: "Inop table does not apply. DME required.")
        XCTAssertNil(solve(m, .lpv, inop: [.approachLights])?.visibility)
    }

    /// 02146RY6R (Guam): the sentence names no line, and the one after it names Circling. The plate's own
    /// figures were passed over for the FAA table's.
    func testTheNextSentenceDoesNotNarrowTheInoperativeNote() {
        let m = plate([(.lnav, 980, .sm(0, 3, 4))],
                      notes: "For inop ALS, increase Cat A and B visibility to 1 SM, and Cat C and D to 2 SM. "
                           + "Circling NA southeast of Rwy 6R-24L.")
        XCTAssertNil(solve(m, .lnav, inop: [.approachLights])?.visibility)
        XCTAssertEqual(solve(m, .lnav)?.visibility, .sm(0, 3, 4))
        let table = "Inop table does not apply. LNAV/VNAV NA below -15°C."
        XCTAssertTrue(PlateNoteParser.inoperativeNote(table, mayConcern: .lpv))
        let named = "For inop ALS, increase LNAV Cat C visibility to 2 SM. Circling NA at night."
        XCTAssertFalse(PlateNoteParser.inoperativeNote(named, mayConcern: .lpv))
        XCTAssertTrue(PlateNoteParser.inoperativeNote(named, mayConcern: .lnav))
    }

    /// An inoperative VGSI is about night circling, not about landing visibility.
    func testVGSINoteIsNotAnInoperativeLightsNote() {
        let m = plate([(.lpv, 900, .sm(0, 1, 2))], notes: "When VGSI inop, Circling Rwy 18 NA at night.")
        XCTAssertEqual(solve(m, .lpv, inop: [.approachLights])?.visibility, .sm(0, 3, 4))
    }

    /// 05599IL26R prints 886 and the table read gives 86. The other line's touchdown elevation gives it away.
    func testADigitLostFromTheAltitudeIsWithheld() {
        func v(_ alt: Int, _ hat: Int) -> PlateMinima.Value {
            .init(altitudeFtMSL: alt, visibility: .sm(1), heightAboveFt: hat, ceilingFt: nil, isNA: false, rawText: "x")
        }
        func m(_ rows: [(PlateMinima.Kind, Int, Int)]) -> PlateMinima {
            PlateMinima(airport: "KTST", approachName: "T", rows: rows.enumerated().map {
                .init(label: $1.0.shortLabel, kind: $1.0, values: [.a: v($1.1, $1.2)], hasInopAsterisk: false, pageY: Double($0) * 10)
            }, conditionals: [], notes: [], amendment: nil, cycle: "2613")
        }
        let two = m([(.ils, 86, 250), (.localizer, 1_060, 424)])
        XCTAssertNil(solve(two, .ils)?.altitudeFtMSL)
        XCTAssertFalse(solve(two, .ils)?.isUsable ?? true, "and it must not win the lowest-minimums ranking")
        let three = m([(.lpv, 359, 281), (.baroVNAV, 53, 375), (.lnav, 500, 422)])
        XCTAssertNil(solve(three, .baroVNAV)?.altitudeFtMSL)
        XCTAssertEqual(solve(three, .lpv)?.altitudeFtMSL, 359)
        XCTAssertEqual(solve(three, .lnav)?.altitudeFtMSL, 500)
    }

    // MARK: lines with a condition

    private func line(_ label: String, _ kind: PlateMinima.Kind, _ altitude: Int, marks: String = "",
                      vis: Vis = .sm(1)) -> PlateMinima.Row {
        let v = PlateMinima.Value(altitudeFtMSL: altitude, visibility: vis, heightAboveFt: altitude - 100, ceilingFt: nil,
                                  isNA: false, rawText: "x")
        return PlateMinima.Row(label: label, kind: kind, values: [.a: v, .b: v], hasInopAsterisk: marks.contains("*"),
                               pageY: Double(altitude), marks: marks)
    }
    private func table(_ rows: [PlateMinima.Row], _ blocks: [PlateMinima.ConditionalBlock] = []) -> PlateMinima {
        PlateMinima(airport: "KTST", approachName: "T", rows: rows, conditionals: blocks, notes: [], amendment: nil, cycle: "2613")
    }

    /// 00349RY34, Roanoke: 1560 needs a climb of 405 feet per NM. The brief read "DA 1560, LPV" for everyone.
    func testTheBriefQuotesTheLineWithNoCondition() {
        let m = table([line("LPV DA", .lpv, 1_560, marks: "#"), line("LPV DA", .lpv, 2_568), line("LNAV MDA", .lnav, 2_640)])
        let brief = MinimaSolver.briefLine(m) { $0 == .lpv || $0 == .lnav }
        XCTAssertEqual(brief?.solution.altitudeFtMSL, 2_568)
        XCTAssertEqual(brief?.solution.label, "LPV DA")
        XCTAssertEqual(MinimaSolver.unrestrictedLines(m).map(\.index), [1, 0])
    }

    func testTheBriefKeepsTheMarkWhenThereIsNoOtherLine() {
        let m = table([line("LPV DA", .lpv, 1_560, marks: "#")])
        XCTAssertEqual(MinimaSolver.briefLine(m) { $0 == .lpv }?.solution.label, "LPV DA #")
        let advice = MinimaSolver.solve(m, request: .init(kind: .lpv))?.advisories ?? []
        XCTAssertTrue(advice.contains { $0.contains("marked #") }, "\(advice)")
    }

    func testTheBriefNamesTheHighestRNPLine() {
        let m = table([line("RNP 0.11 DA", .rnpAR, 400), line("RNP 0.30 DA", .rnpAR, 700)])
        let brief = MinimaSolver.briefLine(m) { $0 == .rnpAR }
        XCTAssertEqual(brief?.solution.label, "RNP 0.30 DA")
        XCTAssertEqual(brief?.solution.altitudeFtMSL, 700)
        XCTAssertEqual(brief?.solution.needsApproval, true)
    }

    /// A Category II line is never the one quoted beside an ordinary ILS line.
    func testTheBriefDoesNotQuoteACategoryTwoLine() {
        let m = table([line("S-ILS 4R CAT II RA", .ils, 200, vis: .rvrFt(1_200)), line("S-ILS 4R", .ils, 300)])
        XCTAssertEqual(MinimaSolver.briefLine(m) { $0 == .ils }?.solution.altitudeFtMSL, 300)
    }

    /// The solver withholds a line it doubts, and the brief must not go around it.
    func testTheBriefDoesNotQuoteAWithheldLine() {
        let bad = PlateMinima.Value(altitudeFtMSL: 86, visibility: .sm(1), heightAboveFt: 250, ceilingFt: nil, isNA: false, rawText: "x")
        let m = table([PlateMinima.Row(label: "S-ILS 26R", kind: .ils, values: [.a: bad], hasInopAsterisk: false, pageY: 1),
                       line("S-LOC 26R", .localizer, 1_060)])
        XCTAssertNil(MinimaSolver.briefLine(m) { $0 == .ils || $0 == .localizer })
    }

    func testAConditionThatDoesNotSettleTheLineShowsNoFigure() {
        let base = [line("S-ILS 4R", .ils, 300), line("S-LOC 4R", .localizer, 500)]
        func block(_ h: String, _ rows: [PlateMinima.Row], incomplete: Bool = false) -> PlateMinima.ConditionalBlock {
            .init(heading: h, question: h + "?", rows: rows, isIncomplete: incomplete)
        }
        let partial = table(base, [block("H1", [line("S-ILS 4R", .ils, 400)], incomplete: true)])
        XCTAssertEqual(MinimaSolver.solve(partial, request: .init(kind: .localizer))?.altitudeFtMSL, 500)
        let missing = MinimaSolver.solve(partial, request: .init(kind: .localizer, conditionals: ["H1"]))
        XCTAssertNil(missing?.altitudeFtMSL, "the block has a line that was not read, and it may be this one")
        XCTAssertTrue(missing?.advisories.contains { $0.contains("Use the plate") } ?? false)
        XCTAssertEqual(MinimaSolver.solve(partial, request: .init(kind: .ils, conditionals: ["H1"]))?.altitudeFtMSL, 400)
        let two = table(base, [block("H1", [line("S-ILS 4R", .ils, 400)]), block("H2", [line("S-ILS 4R", .ils, 600)])])
        XCTAssertNil(MinimaSolver.solve(two, request: .init(kind: .ils, conditionals: ["H1", "H2"]))?.altitudeFtMSL)
        XCTAssertTrue(MinimaSolver.hasHigherConditionalLine(two, kind: .ils, category: .a, than: 300))
        XCTAssertFalse(MinimaSolver.hasHigherConditionalLine(two, kind: .localizer, category: .a, than: 500))
    }

    /// The altimeter note's DA increase is for the LDA/GS line and its MDA increase is for the LDA line.
    func testAnLDAWithAGlideslopeTakesTheDAIncrease() {
        let m = plate([(.ldaGS, 1_857, .sm(2)), (.localizer, 1_880, .sm(2))],
                      notes: "When local altimeter setting not received, use Lynchburg altimeter setting and increase all DA 64 feet and all MDA 80 feet.")
        XCTAssertEqual(solve(m, .ldaGS, remote: true)?.altitudeFtMSL, 1_921)
        XCTAssertEqual(solve(m, .localizer, remote: true)?.altitudeFtMSL, 1_960)
        XCTAssertEqual(solve(m, .ldaGS)?.altitudeKind, "DA")
    }

    /// 09434R19, Richfield: LP MDA * 5880 was quoted alone. The plain line, 7340, could not be read.
    func testAMarkedFigureSaysTheHigherLineMayBeMissing() throws {
        func higher(_ m: PlateMinima, _ refusals: [String], _ kind: PlateMinima.Kind) throws -> Bool {
            let brief = try XCTUnwrap(MinimaSolver.briefLine(m) { $0 == kind })
            return MinimaSolver.mayBeHigher(brief.solution, category: brief.category, in: .init(minima: m, refusals: refusals))
        }
        let unread = ["“LP MDA”: could not read “7340-114”."]
        let marked = table([line("LP MDA", .lp, 5_880, marks: "*")])
        XCTAssertTrue(try higher(marked, unread, .lp))
        XCTAssertFalse(try higher(marked, [], .lp), "every line was read, and there is no other")
        XCTAssertFalse(try higher(table([line("LP MDA", .lp, 7_340)]), unread, .lp), "the plain line is the one quoted")
        let block = PlateMinima.ConditionalBlock(heading: "H", question: "H?", rows: [line("LP MDA", .lp, 7_500)])
        XCTAssertTrue(try higher(table([line("LP MDA", .lp, 7_340)], [block]), [], .lp))
    }

    /// 05760RZ18, Titusville: the Melbourne altimeter block prints only LNAV/VNAV. LPV stayed at 332 with it on.
    func testALineLeftOutOfAnotherAltimetersMinimumsShowsNoFigure() {
        let note = "Baro-VNAV NA when using Melbourne altimeter setting."
        func solved(_ heading: String, _ kind: PlateMinima.Kind, on: Bool = true) -> MinimaSolver.Solution? {
            let block = PlateMinima.ConditionalBlock(heading: heading, question: "Q?", rows: [line("LNAV/VNAV DA", .baroVNAV, 437)])
            let m = PlateMinima(airport: "KTIX", approachName: "T", rows: [line("LPV DA", .lpv, 332), line("LNAV/VNAV DA", .baroVNAV, 377)],
                                conditionals: [block], notes: PlateNoteParser.notes(inText: note), amendment: nil, cycle: "2613")
            return MinimaSolver.solve(m, request: .init(kind: kind, conditionals: on ? [heading] : []))
        }
        let melbourne = "MELBOURNE ALTIMETER SETTING MINIMUMS"
        XCTAssertEqual(solved(melbourne, .lpv, on: false)?.altitudeFtMSL, 332)
        XCTAssertNil(solved(melbourne, .lpv)?.altitudeFtMSL)
        XCTAssertNil(solved(melbourne, .lpv)?.visibility)
        XCTAssertTrue(solved(melbourne, .lpv)?.advisories.contains { $0.contains("no figure for this line") } ?? false)
        XCTAssertEqual(solved(melbourne, .baroVNAV)?.altitudeFtMSL, 437)
        XCTAssertEqual(solved(melbourne, .baroVNAV)?.advisories.contains(note), true)
        XCTAssertEqual(solved(melbourne, .baroVNAV, on: false)?.advisories.contains(note), false)
        XCTAssertEqual(solved("TINKE FIX MINIMUMS", .lpv)?.altitudeFtMSL, 332, "a fix lowers some lines and leaves the rest")
    }
}
