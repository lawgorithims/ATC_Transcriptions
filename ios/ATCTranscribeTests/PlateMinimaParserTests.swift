import XCTest
@testable import ATCTranscribe

/// The table logic, on geometry copied from the real Boston plates.
///
/// The fixtures below use the actual column centres and cell extents measured from `ILS or LOC RWY 4R`
/// and `RNAV (GPS) RWY 4R` at KBOS, so the column-assignment rules are exercised against the layout they
/// were written for rather than an idealised one.
final class PlateMinimaParserTests: XCTestCase {

    // MARK: fixtures

    private func word(_ text: String, _ x0: Double, _ x1: Double, _ y: Double, pitch: Double = 3.5) -> PlateWord {
        PlateWord(text: text, x0: x0, x1: x1, yTop: y - 2.5, yBottom: y + 2.5, pitch: pitch)
    }

    /// `CATEGORY  A  B  C  D` at the real Boston column centres.
    private var headerRow: [PlateWord] {
        [word("CATEGORY", 21.7, 52.0, 497),
         word("A", 83.5, 87.5, 497), word("B", 134.0, 138.0, 497),
         word("C", 183.0, 187.0, 497), word("D", 232.5, 236.5, 497)]
    }

    private func parse(_ rows: [[PlateWord]], prose: String = "") -> PlateMinimaParser.Result {
        PlateMinimaParser.parse(words: headerRow + rows.flatMap { $0 }, notesText: prose,
                                airport: "KBOS", approachName: "ILS or LOC RWY 4R", cycle: "2607")
    }

    // MARK: column assignment

    /// A single cell centred across the table applies to EVERY category. This is the commonest layout on
    /// a plate and the one case where horizontal overlap gives the wrong answer: the printed cell only
    /// physically covers the middle columns, so overlap alone would leave A and D with no minimum.
    func testCentredSingleCellAppliesToEveryCategory() {
        let r = parse([[word("S-ILS", 26.5, 45.0, 507), word("4R", 47.0, 54.0, 507),
                        word("218/18", 126.0, 152.0, 507), word("200(200-12)", 159.5, 196.5, 507)]])
        let row = r.minima?.rows.first
        XCTAssertEqual(row?.kind, .ils)
        XCTAssertEqual(row?.categories, [.a, .b, .c, .d])
        for c in [PlateMinima.Category.a, .b, .c, .d] {
            XCTAssertEqual(row?.values[c]?.altitudeFtMSL, 218, "category \(c.rawValue)")
        }
    }

    /// Two cells split the table: A/B take the first, C/D the second.
    /// 05599IL26R, cycle 2613: the 8 of 886 is set a shade apart, and the line used to read DA 86.
    func testALeadingDigitSetApartGoesBackToItsAltitude() {
        let head = PlateMinimaParser.findHeader([
            word("CATEGORY", 136, 165, 100), word("A", 196.5, 200.5, 100), word("B", 247, 251, 100),
            word("C", 295.5, 299.5, 100), word("D", 345, 349, 100)])!
        let row = [word("S-ILS26R", 137, 162.5, 110), word("8", 243, 246.5, 110),
                   word("86-34", 248.5, 266, 110), word("250(300-34)", 271, 308, 110)]
        var refusals: [String] = []
        let r = PlateMinimaParser.parseRow(row, header: head, prose: "", refusals: &refusals)
        XCTAssertEqual(r?.values[.a]?.altitudeFtMSL, 886)
        XCTAssertEqual(r?.values[.d]?.heightAboveFt, 250)
        XCTAssertEqual(r?.label.contains("26R 8"), false, "the digit leaves the label")
    }

    func testARunwayNumberIsNeverTakenForPartOfAnAltitude() {
        let head = PlateMinimaParser.findHeader([
            word("CATEGORY", 25.5, 56, 100), word("A", 84.5, 88.5, 100), word("B", 135, 139, 100),
            word("C", 183.5, 187.5, 100), word("D", 232.5, 236.5, 100)])!
        // The runway sits right beside the altitude, but nothing separates it from the label.
        let near = [word("S-LOC", 26.5, 45.5, 110), word("12", 47.5, 54.5, 110), word("380-34", 56, 77, 110)]
        XCTAssertEqual(PlateMinimaParser.joinSplitAltitude(near, header: head), near)
        let normal = [word("S-LOC", 26.5, 45.5, 110), word("12", 47.5, 54.5, 110), word("380-34", 128, 149, 110)]
        XCTAssertEqual(PlateMinimaParser.joinSplitAltitude(normal, header: head), normal)
    }

    func testTwoCellsSplitTheCategories() {
        let r = parse([[word("S-LOC", 26.5, 45.0, 518), word("4R", 47.0, 54.0, 518),
                        word("440/24", 76.0, 102.0, 518), word("422(500-12)", 110.0, 147.5, 518),
                        word("440/40", 175.0, 201.0, 518), word("422(500-34)", 209.0, 246.5, 518)]])
        let row = r.minima?.rows.first
        XCTAssertEqual(row?.values[.a]?.visibility, .rvrFt(2_400))
        XCTAssertEqual(row?.values[.b]?.visibility, .rvrFt(2_400))
        XCTAssertEqual(row?.values[.c]?.visibility, .rvrFt(4_000))
        XCTAssertEqual(row?.values[.d]?.visibility, .rvrFt(4_000))
    }

    /// A layout that leaves a category unclaimed is refused outright. Filling the gap from a neighbouring
    /// column would be a guess, and the guess would be a minimum altitude.
    func testARowWithAnUnclaimedCategoryIsRefused() {
        let r = parse([[word("S-LOC", 26.5, 45.0, 518), word("4R", 47.0, 54.0, 518),
                        word("440/24422(500-12)", 76.0, 100.0, 518),
                        word("560/40542(600-34)", 175.0, 199.0, 518)]])
        XCTAssertNil(r.minima)
        XCTAssertTrue(r.refusals.contains { $0.contains("did not line up") || $0.contains("no minima row") },
                      "expected a refusal, got \(r.refusals)")
    }

    // MARK: classification

    /// `LNAV/VNAV DA` is typeset as `LNAV/` over `VNAV` with `DA` beside the first line, and the sweep can
    /// return it as `LNAV/DA` on one row and `VNAV` on the next. Reading that as a plain LNAV line would
    /// label a Baro-VNAV DECISION altitude — flown through on a computed path — as a MINIMUM DESCENT
    /// altitude the aircraft is required to level at.
    func testWrappedBaroVNAVLabelIsNotReadAsPlainLNAV() {
        let r = parse([[word("LNAV/DA", 24.5, 57.0, 530),
                        word("514/50", 125.5, 152.0, 530), word("496(500-1)", 155.0, 191.0, 530)],
                       [word("VNAV", 25.0, 41.5, 536)]])
        XCTAssertEqual(r.minima?.rows.first?.kind, .baroVNAV)
        XCTAssertTrue(r.minima?.rows.first?.kind.usesDecisionAltitude == true)
        XCTAssertEqual(r.minima?.rows.first?.label, "LNAV/VNAV DA")
    }

    func testPlainLNAVIsAMinimumDescentAltitude() {
        let r = parse([[word("LNAV", 24.0, 40.0, 546), word("MDA", 44.0, 56.5, 546),
                        word("480/24", 78.0, 104.0, 546), word("462(500-12)", 113.0, 145.5, 546),
                        word("480/50", 177.0, 203.0, 546), word("462(500-1)", 208.0, 243.5, 546)]])
        XCTAssertEqual(r.minima?.rows.first?.kind, .lnav)
        XCTAssertFalse(r.minima?.rows.first?.kind.usesDecisionAltitude ?? true)
    }

    /// When the two stacked lines of `LNAV/VNAV` share one swept band their characters come back
    /// interleaved, as `LVNNAAVV/DA`. Boston's RNAV 4L prints exactly this on its second Baro-VNAV row,
    /// and dropping it would hide a published line whose minima are 88 ft lower than the one shown.
    func testInterleavedStackedLabelStillClassifies() {
        let r = parse([[word("LVNNAAVV/DA", 23.0, 53.0, 533, pitch: 3.0),
                        word("*", 56.0, 59.0, 533, pitch: 3.0),
                        word("680-178", 122.0, 148.0, 533, pitch: 3.0),
                        word("666(700-178)", 155.0, 195.0, 533, pitch: 3.0)]])
        XCTAssertEqual(r.minima?.rows.first?.kind, .baroVNAV)
        XCTAssertEqual(r.minima?.rows.first?.label, "LNAV/VNAV DA")
        XCTAssertEqual(r.minima?.rows.first?.hasInopAsterisk, true)
        XCTAssertEqual(r.minima?.rows.first?.values[.a]?.altitudeFtMSL, 680)
    }

    /// A single V cannot spell VNAV, so an ordinary LNAV line is not swept up by the subsequence rule.
    func testPlainLNAVIsNotMistakenForBaroVNAVBySubsequence() {
        XCTAssertEqual(PlateMinimaParser.classify("LNAV MDA"), .lnav)
        XCTAssertNil(PlateMinimaParser.classify("LNAV/ MDA"), "half a label is withheld, not guessed")
        XCTAssertFalse(PlateMinimaParser.containsSubsequence("LNAVMDA", "VNAV"))
    }

    /// 05426R30 (KOWA RNAV 30), cycle 2613. `LNAV/` sits above the numbers and `VNAV` below them. The lower half
    /// used to be lost, and the 1567 DA was shown as an LNAV MDA. The LNAV MDA is 1580.
    func testBothHalvesOfAStackedLabelReachTheirNumbers() {
        let r = parse([[word("LPV", 24.0, 34.5, 507.32), word("DA", 50.0, 58.5, 507.32),
                        word("1345-12", 125.5, 153.5, 507.32), word("200(200-12)", 160.5, 200.0, 507.32)],
                       [word("LNAV/", 24.5, 47.0, 517.07)],
                       [word("DA", 50.0, 58.5, 520.57), word("1567-1", 127.0, 152.5, 520.57),
                        word("422(500-1)", 162.0, 198.0, 520.57)],
                       [word("VNAV", 24.5, 43.0, 524.57)],
                       [word("LNAV", 24.0, 41.0, 534.32), word("MDA", 45.0, 58.5, 534.32),
                        word("1580-12", 76.5, 103.5, 534.32), word("435(500-12)", 110.5, 150.0, 534.32),
                        word("1580-34", 175.5, 203.0, 534.32), word("435(500-34)", 209.5, 249.0, 534.32)]],
                      prose: "LPV DA LNAV/ DA VNAV LNAV MDA")
        XCTAssertEqual(r.minima?.rows.map(\.kind), [.lpv, .baroVNAV, .lnav])
        XCTAssertEqual(r.minima?.rows.map(\.label), ["LPV DA", "LNAV/VNAV DA", "LNAV MDA"])
        XCTAssertEqual(r.minima?.rows.map { $0.values[.a]?.altitudeFtMSL }, [1_345, 1_567, 1_580])
    }

    /// 00078RY36 (KCLT RNAV Y 36): `LNAV/` is nearer the LPV line above it than its own line below. It took the
    /// LPV line's name, and LNAV/VNAV was read as 927 instead of 1229.
    func testTheUpperHalfOfALabelNeverJoinsTheLineAbove() {
        let r = parse([[word("LPV", 24.0, 37.0, 508.5), word("DA", 48.0, 57.0, 508.5),
                        word("927/18", 125.0, 153.0, 508.5), word("200(200-12)", 159.0, 197.0, 508.5)],
                       [word("LNAV/", 24.0, 47.0, 515.3)],
                       [word("VNAV", 24.0, 43.0, 522.5), word("DA", 48.0, 57.0, 522.5),
                        word("1229/55", 124.0, 155.0, 522.5), word("502(500-1)", 162.0, 199.0, 522.5)]])
        XCTAssertEqual(r.minima?.rows.map(\.kind), [.lpv, .baroVNAV])
        XCTAssertEqual(r.minima?.rows.map { $0.values[.a]?.altitudeFtMSL }, [927, 1_229])
    }

    /// A lost half, or two names on one line, is withheld.
    func testALabelThatContradictsItselfIsWithheld() {
        for label in ["LNAV/ VNAV MDA", "LNAV DA", "LPV MDA", "LPV DA LNAV/", "VNAV DA", "S-ILS 9 S-LOC 9", "DA"] {
            XCTAssertNil(PlateMinimaParser.classify(label), label)
        }
        XCTAssertEqual(PlateMinimaParser.classify("LNAV/ DA"), .baroVNAV)
        XCTAssertEqual(PlateMinimaParser.classify("LP MDA"), .lp)
        XCTAssertEqual(PlateMinimaParser.classify("S-ILS 6 SA CAT II RA"), .ils)
        XCTAssertEqual(PlateMinimaParser.classify("S-LDA/GS 34"), .localizer)
        XCTAssertEqual(PlateMinimaParser.classify("RNP 0.30 DA"), .rnpAR)
    }

    /// 00582IL16L (KSEA): Cat A's cell came back garbled and went to the label. The line was then shown as
    /// `S-ILS 73` with the other cell's figure for every category.
    func testACellLeftInTheLabelWithholdsTheLine() {
        let r = parse([[word("LPV DA", 22.5, 53.0, 507),
                        word("318/45", 121.0, 147.5, 507), word("304(300-78)", 157.5, 195.5, 507)],
                       [word("S-ILS16L", 24.0, 51.0, 520), word("26659(73/020-102)", 68.0, 105.0, 520),
                        word("632/18", 153.0, 179.0, 520), word("200(200-12)", 182.0, 219.0, 520)]])
        XCTAssertEqual(r.minima?.rows.map(\.kind), [.lpv])
        XCTAssertTrue(r.refusals.contains { $0.contains("could not be identified") }, "got \(r.refusals)")
    }

    /// 00071I3: neither the label nor the numbers of the S-LOC line can be read. The pilot is still told.
    func testALineLostWholeIsStillReported() {
        let header = PlateMinimaParser.findHeader(headerRow)!
        var refusals: [String] = []
        XCTAssertNil(PlateMinimaParser.parseRow([word("S-LOC3", 24.0, 48.0, 520), word("394(", 68.0, 82.0, 520),
                                                 word("01-2", 126.0, 140.0, 520), word("645(700-12)", 159.5, 196.5, 520)],
                                                header: header, prose: "", refusals: &refusals))
        XCTAssertEqual(refusals.count, 1)
    }

    /// 00110IL7L (KDAB): Cat A circling is 540, Cat C is 680 and Cat D is 700, set on another line. Every
    /// category used to be shown 540.
    func testOneCategorysCellIsNotGivenToTheOthers() {
        let r = parse([[word("S-LOC07L", 27.0, 59.5, 534.5), word("380/40", 126.0, 152.5, 534.5),
                        word("350(400-34)", 165.0, 197.5, 534.5)],
                       [word("680-134", 172.5, 199.0, 544.0), word("700-2", 225.0, 245.5, 544.0)],
                       [word("CIRCLING", 27.0, 53.0, 548.3), word("540-1", 81.5, 101.5, 548.3),
                        word("506(600-1)", 107.5, 143.0, 548.3)]])
        XCTAssertEqual(r.minima?.rows.map(\.kind), [.localizer])
        XCTAssertTrue(r.refusals.contains { $0.contains("only one category") }, "got \(r.refusals)")
    }

    /// A course printed beside the table is not part of the label, and must not cost the pilot the line.
    func testTextLeftOfTheTableIsNotPartOfTheLabel() {
        let header = PlateMinimaParser.findHeader(headerRow)!
        var refusals: [String] = []
        let r = PlateMinimaParser.parseRow([word("285°", 4.0, 18.0, 507), word("LPV", 24.0, 34.0, 507),
                                            word("DA", 48.0, 57.0, 507), word("343/24", 126.0, 152.0, 507),
                                            word("200(200-12)", 159.5, 196.5, 507)],
                                           header: header, prose: "", refusals: &refusals)
        XCTAssertEqual(r?.kind, .lpv)
        XCTAssertEqual(r?.label, "LPV DA")
    }

    /// A row with readable minima but an unreadable label must SAY so. Silently dropping it leaves the
    /// pilot with a short table and no sign that a published line is missing from it.
    func testRowWithValuesButNoRecognisableLabelIsReported() {
        let r = parse([[word("LPV DA", 22.5, 53.0, 507),
                        word("318/45", 121.0, 147.5, 507), word("304(300-78)", 157.5, 195.5, 507)],
                       [word("QQQZZ", 23.0, 53.0, 520),
                        word("680-178", 122.0, 148.0, 520), word("666(700-178)", 155.0, 195.0, 520)]])
        XCTAssertEqual(r.minima?.rows.count, 1)
        XCTAssertTrue(r.refusals.contains { $0.contains("could not be identified") },
                      "expected a refusal naming the dropped line, got \(r.refusals)")
    }

    // MARK: conditional blocks

    /// Boston's `# APPROACH MINIMA WHEN CONTROL TOWER REPORTS TALL VESSELS IN APPROACH AREA` becomes a
    /// question with an answer, instead of fine print between two tables.
    func testConditionalBlockBecomesAQuestion() {
        let prose = "#APPROACH MINIMA WHEN CONTROL TOWER REPORTS TALL VESSELS IN APPROACH AREA"
        let r = parse([[word("S-ILS", 26.5, 45.0, 507), word("4R", 47.0, 54.0, 507),
                        word("218/18", 126.0, 152.0, 507), word("200(200-12)", 159.5, 196.5, 507)],
                       [word("#APPROACHMINIMAWHENCONTROLTOWERREPORTSTALL", 54.0, 227.5, 526, pitch: 4.0)],
                       [word("VESSELSINAPPROACHAREA", 101.5, 181.5, 533)],
                       [word("S-ILS", 23.5, 42.0, 544), word("4R", 44.0, 51.0, 544),
                        word("374/40", 126.0, 152.5, 544), word("356(400-34)", 159.5, 197.0, 544)]],
                      prose: prose)
        XCTAssertEqual(r.minima?.rows.count, 1, "the base table keeps only the unconditional row")
        XCTAssertEqual(r.minima?.rows.first?.values[.a]?.altitudeFtMSL, 218)
        XCTAssertEqual(r.minima?.conditionals.count, 1)
        XCTAssertEqual(r.minima?.conditionals.first?.question,
                       "Control tower reports tall vessels in approach area?")
        XCTAssertEqual(r.minima?.conditionals.first?.rows.first?.values[.a]?.altitudeFtMSL, 374)
    }

    /// A standing annotation is not a condition. Without this, `AUTHORIZATION REQUIRED` over an RNP AR
    /// line would capture every row beneath it and hide the base minima behind a meaningless toggle.
    func testStandingAnnotationDoesNotOpenAConditionalBlock() {
        let r = parse([[word("RNP", 24.0, 36.0, 507), word("0.30", 38.0, 52.0, 507),
                        word("DA", 54.0, 62.0, 507),
                        word("5683/26", 126.0, 155.0, 507), word("326(300-12)", 159.5, 196.5, 507)],
                       [word("AUTHORIZATIONREQUIRED", 60.0, 180.0, 520)]])
        XCTAssertEqual(r.minima?.conditionals.count, 0)
        XCTAssertEqual(r.minima?.rows.count, 1)
    }

    // MARK: header

    /// The header row also carries text from the panels beside the table, some of it a bare capital
    /// letter. Only letters in strict alphabetical order at a regular spacing are columns.
    func testStrayCapitalsBesideTheTableAreNotCategories() {
        let words = headerRow + [word("P", 300.0, 305.0, 497), word("A", 340.0, 345.0, 497)]
        let header = PlateMinimaParser.findHeader(words)
        XCTAssertEqual(header?.centers.count, 4)
        XCTAssertEqual(header?.centers.last?.0, .d)
        XCTAssertLessThan(header?.bandRight ?? 999, 290, "band must not reach the panels on the right")
    }

    func testNoHeaderMeansNoMinima() {
        let r = PlateMinimaParser.parse(words: [word("LNAV", 24, 40, 546)], notesText: "",
                                        airport: "KBOS", approachName: "X", cycle: "2607")
        XCTAssertNil(r.minima)
        XCTAssertFalse(r.refusals.isEmpty)
    }

    // MARK: cell reconciliation

    /// A cell split in the middle is rejoined only because the join PARSES and the halves do not.
    func testFragmentsAreRejoinedWhenOnlyTheJoinIsAValue() {
        let header = PlateMinimaParser.findHeader(headerRow)!
        let groups = [(text: "440/24", range: 76.0...102.0), (text: "422(500-12)", range: 110.0...147.5)]
        let out = PlateMinimaParser.reconcile(groups, header: header)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.text, "440/24422(500-12)")
    }

    /// Text that parses as nothing and sits under no column is discarded, not allowed to refuse the row.
    func testOffColumnJunkIsDiscarded() {
        let header = PlateMinimaParser.findHeader(headerRow)!
        let groups = [(text: "218/18200(200-12)", range: 126.0...196.5),
                      (text: "Min:Sec", range: 259.0...282.0)]   // begins past the last column
        let out = PlateMinimaParser.reconcile(groups, header: header)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.text, "218/18200(200-12)")
    }
}
