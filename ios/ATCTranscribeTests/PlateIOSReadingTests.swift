import XCTest
@testable import ATCTranscribe

/// Tables and notes as PDFKit returns them on iOS 27.3 and iOS 26.5, cycle 2613, taken from the simulators.
///
/// iOS 27 puts the small digit of a fraction up to three characters too far left: `(200-½)` comes back as `(2020-1 )`
/// and `RA 110/12 100` as `1120/1 100`. macOS, where these readers were first checked, does not.
final class PlateIOSReadingTests: XCTestCase {

    /// `478.0 CATEGORY@134-163 | A@189-193`: a height on the page, then each run of text and its left and right edge.
    private func plate(_ lines: [String], prose: String) -> PlateMinimaParser.Result {
        let words = lines.flatMap { line -> [PlateWord] in
            let head = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard head.count == 2, let y = Double(head[0]) else { return [] }
            return head[1].components(separatedBy: " | ").compactMap { item in
                guard let at = item.lastIndex(of: "@") else { return nil }
                let edges = item[item.index(after: at)...].split(separator: "-").compactMap { Double($0) }
                guard edges.count == 2 else { return nil }
                return PlateWord(text: String(item[..<at]), x0: edges[0], x1: edges[1], yTop: y - 2.5, yBottom: y + 2.5, pitch: 4)
            }
        }
        return PlateMinimaParser.parse(words: words, notesText: prose, airport: "K", approachName: "T", cycle: "2613")
    }

    private func names(_ r: PlateMinimaParser.Result) -> [String] { r.minima?.rows.map(\.name) ?? [] }

    // MARK: Category II

    /// 00166I27LC2_3, iOS 27. RA 110/12 100 DA 754 came back as 1120/1 100, and was shown as RVR 1100 and a height of 0.
    func testACategoryIIFigureWithAMovedDigitIsWithheld() {
        let r = plate(["503.7 CATEGORY@138-168.5 | A@196.5-200.5 | B@246.5-250.5 | C@295.5-299.5 | D@345-349",
                       "512.2 S-ILS@139-154.5 | 27L@157.5-168 | CATIIR@230-244.5 | A@247-250.5 | 1120/1@254.5-274 | 100@284-294.5 | DA@297-305.5 | 754@308-318.5",
                       "521.4 S-ILS@139-155 | 27L@157.5-168.5 | CATIII@248-269 | RVR06@272.5-293.5"],
                      prose: "TDZE 654 CATEGORY A B C D S-ILS 27L RA 110/12CAT II 100 DA 754 S-ILS 27L CAT III RVR 06 CATEGORY")
        let shown = (r.minima?.rows ?? []).filter { $0.values.values.contains { $0.altitudeFtMSL != nil } }
        XCTAssertEqual(shown.map(\.name), [])
        XCTAssertFalse(r.refusals.isEmpty)
    }

    /// 00084I6LC2_3, iOS 27. RA 111/12 100 DA 873.
    func testACategoryIIFigureOutsideTheFAASetIsWithheld() {
        let r = plate(["502.2 CATEGORY@25.5-54.5 | A@83.5-87.5 | B@133.5-137.5 | C@182.5-186.5 | D@232.5-236.5",
                       "511.4 S-ILS6L@29.5-53 | R@130.5-134 | A@136.5-140 | 1121/1@144.5-163.5 | 100@176.5-187 | DA@191-199.5 | 873@202-212.5",
                       "520.4 S-ILS6L@29.5-54 | CATIII@134.5-157 | RVR06@161-183.5"],
                      prose: "TDZE 773 CATEGORY A B C D S-ILS 6L RA 111/12CAT II 100 DA 873 9000 X 150 P A P 6L 6R A5 CATEGORY I")
        let shown = (r.minima?.rows ?? []).filter { $0.values.values.contains { $0.altitudeFtMSL != nil } }
        XCTAssertEqual(shown.map(\.name), [])
        XCTAssertFalse(r.refusals.isEmpty)
    }

    /// 09077I34LC2_3, iOS 27. RA 108/12 100 DA 5427.
    func testACategoryIIFigureAtAHighAirportIsWithheld() {
        let r = plate(["504.1 CATEGORY@136-166.5 | A@196.5-200.5 | B@246.5-250.5 | C@295.5-299.5 | D@345-349",
                       "515.1 S-ILS34L@138.5-166 | CATIIR@229.5-245.5 | A@248-251.5 | 1028/1@255.5-274.5 | 100@283.5-294 | DA@298-306.5 | 5427@309-323",
                       "526.1 S-ILS34L@138.5-166.5 | CATIII@248.5-270 | RVR@274.5-289 | 03@291.5-299.5"],
                      prose: "CATEGORY A B C D S-ILS 34L RA 108/12CAT II 100 DA 5427 S-ILS 34L CAT III RVR 03 CATEGORY ")
        let shown = (r.minima?.rows ?? []).filter { $0.values.values.contains { $0.altitudeFtMSL != nil } }
        XCTAssertEqual(shown.map(\.name), [])
        XCTAssertFalse(r.refusals.isEmpty)
    }

    // MARK: a line lost beside one of the same name

    /// 05983IL10, iOS 27. S-ILS 10* (6791) could not be confirmed, and its mark was put on the ordinary line, 7414.
    func testTheMarkOfALostLineIsNotPutOnTheOrdinaryOne() {
        let r = plate(["482.3 CATEGORY@23.5-54 | A@84-88 | B@134.5-138.5 | C@183.5-187.5 | D@233-237",
                       "495.8 S-ILS10*@25.5-52.5 | 6791-34@127-154 | 200(2040-3@163.5-188.5 | )@192-195.5",
                       "513.0 S-ILS10@25.5-48.5 | 7414-2@129.5-154 | 823(900-2)@158.5-194",
                       "528.5 S-LOC10@26-53 | 7760-1@74.5-99.5 | 7760-114@120-150.5 | 7760-3@175.5-200.5 | 1169(1200-3)@203.5-246.5",
                       "535.0 1169(1200-1)@66-108.5 | 1169(1200-141)@112.5-158"],
                      prose: "TDZE 6591 CATEGORY A B C D P 28 S-ILS 10 * 6791- 3 4 3 4200 (200- ) S-ILS 10 S-LOC 10 7760-3 1169 (1200-3) 7760-1 CIRCLING 1169 (1200-1) 7760-1 1 4 1154 (1200-1 )1 4 7414-2 823 (900-2) 7760-11 4 1169 (1200-1 )1 4 7760-1 1 2 1154 (1200-1 )1 2 7900-3 8200-3 REI")
        XCTAssertFalse((r.minima?.rows ?? []).contains { $0.isMarked && $0.values[.a]?.altitudeFtMSL == 7_414 })
        XCTAssertFalse((r.minima?.rows ?? []).contains { !$0.isMarked && $0.values[.a]?.altitudeFtMSL == 6_791 })
    }

    /// 00213RZ19, iOS 27. LPV DA* is 1021 and LPV DA is 1097.
    func testTheMarkedAndThePlainLPVKeepTheirOwnMarks() {
        let r = plate(["492.1 CATEGORY@26.5-55.5 | A@84-88 | B@133.5-137.5 | C@182.5-186.5 | D@232-236",
                       "503.1 LPV@24-36 | DA*@46-59.5 | 1021/40@125-156 | 267(3040-3@166-191.5 | )@194.5-198.5",
                       "517.4 LPV@24-36 | DA@46-55 | 1097/40@125-156 | 343(400-34)@161-196",
                       "530.6 LVNNAAVV/@23-44.5 | DA#@47.5-60 | 1077/40@125-156 | 323(400-34)@161-196 | RLLSRwy1@260.5-291.5"],
                      prose: "CATEGORY A B LPV DA * LPV DA LNAV/ VNAV # DA LNAV/ DA VNAV KANSAS CITY, MISSOURI Amdt 2A 19MAR26 D TDZE 754 192° 19 A4 P TWR 6827 X 150 22 V 5050 X 100 V V 4 1 RLLS Rwy 1 REIL Rwys 1 and 22 1468-13 4 714 (800-1 )3 4 HIRL Rwys 4-22 and 1-19 KANSAS CITY DOWNTOWN/WHEELER FLD (MKC) 39°07'N-94°36'W RNAV (GPS) Z RWY 19 7.1 NM C D 102")
        let lpv = (r.minima?.rows ?? []).filter { $0.kind == .lpv }
        XCTAssertFalse(lpv.contains { $0.isMarked && $0.values[.a]?.altitudeFtMSL == 1_097 })
        XCTAssertFalse(lpv.contains { !$0.isMarked && $0.values[.a]?.altitudeFtMSL == 1_021 })
    }

    /// 05132IL34L, both systems. The plain S-LOC 34L is unreadable, and the lower one that needs JUCZU stood alone.
    func testALineUnderAConditionIsNeverTheOrdinaryOne() {
        let r = plate(["482.5 CATEGORY@136-166 | A@191-195 | B@231-235 | C@270-274 | D@310-314 | E@350-354",
                       "491.3 S-ILS34L@135.5-163.5 | 529/18@239.5-266 | 200(200-12)@271-306.5",
                       "508.3 SC-ILRCOLCIN3G4@136-162.5 | L*@164-170 | 583484@177-187.5 | 8(06/004-010-1)51515@189-222 | 94(50(06000--0134-)1)@223.5-250.5 | 59540(600-01821-4211@258.5-285.5 | 0)/5615946(50710-102(-52)0@287-330.5 | 06-19140)(4700-02-12212)@332-369.5",
                       "524.3 JUCZUDMEMINIMUMS#@230.5-301.5",
                       "534.8 S-LOC34L@136-168 | 760/40@232.5-259 | 431(500-34)@264.5-299.5",
                       "547.0 CIRC@136-148 | LIN@149.5-157.5 | G@159.5-162 | 53@176-182 | 48@183.5-187 | (8600-01-1)@188.5-210.5 | 55@216.5-222.5 | 94@224-226.5 | 0(600-01-1)@228.5-251 | 59540(600-0121-211@258.5-285.5 | )@290.5-293 | 61946(070-02-2)@295.5-330 | 61940@332.5-343 | (4700-02-12212)@344.5-369.5"],
                      prose: "TDZE 329 CATEGORY A B C D E S-ILS 34L 529/18 200 (200- )1 2 S-LOC 34L * 840/40 511 (500- )3 4 840/55 511 (500-1) CIRCLING 880-1 534 (600-1) 900-1 900-1 1 2 1 554 (600-1) 2554 (600-1 ) 960-2 614 (700-2) 1040-2 1 2 694 (700-2 )1 2 JUCZU DME MINIMUMS # FAF to MAP 4.4 NM S-LOC 34L Knots 60 90 120 150 180 CIRCLING Min:Sec 4:24 2:56 2:12 1:46 1:28 JACKSON, MISSISSIPPI Amdt 7 12JUN25 760/40 431 (500- )3 4 880-1 900-1 900-1 1 534 (6")
        XCTAssertFalse((r.minima?.rows ?? []).contains { $0.kind == .localizer })
        XCTAssertFalse((r.minima?.conditionals ?? []).flatMap(\.rows).contains { $0.kind == .localizer && !$0.isMarked })
        XCTAssertTrue(r.refusals.contains { $0.contains("with and without a mark") }, "\(r.refusals)")
        XCTAssertEqual(r.minima?.conditionals.first?.isIncomplete, true)
    }

    /// 00253IL36L, iOS 26.5. Category E needs RVR 2400, printed over two rows. It was shown with the 1800 of A to D.
    func testAFigureStandingApartFromItsLineWithholdsTheLine() {
        let r = plate(["498.5 CATEGORY@136-165 | A@191-195 | B@231.5-235.5 | C@271.5-275.5 | D@310.5-314.5 | E@350-354",
                       "509.5 521/24@338.5-366",
                       "513.0 S-ILS36L@138-166 | 521/18@223.5-249.5 | 200(200-12)@253.5-294",
                       "517.2 200(200-12)@333.5-373",
                       "525.0 760/40@259.5-286",
                       "532.2 S-LOC36L@138-170 | 760/24@181.5-208 | 439(500-12)@210.5-250 | 439(500-34)@254-293.5 | 760/50@301-327.5 | 439(500-1)@330-366"],
                      prose: "TDZE 321 CATEGORY S-ILS 36L A B C D E 521/18 12 200 (200- ) 521/24 200 (200- ) 1 2 S-LOC 36L 1 760/24 439 (500- )")
        XCTAssertNotEqual(r.minima?.rows.first { $0.kind == .ils }?.values[.e]?.visibility?.label, "RVR 1800")
        XCTAssertFalse(r.refusals.isEmpty)
    }

    // MARK: a moved digit that can be put back

    /// 00024R8, iOS 27: `446(500-1⅜)` as `446(5008-13 )`. 00026IL10: `460(500-½)` as `460(5020-1 )`.
    func testAFractionDigitLeftInTheCeilingGoesBackToTheVisibility() {
        let r = plate(["499.5 CATEGORY@23.5-54 | A@83.5-87.5 | B@133.5-137.5 | C@182.5-186.5 | D@231.5-235.5",
                       "513.5 LP@26-33.5 | MDA@44-58 | 440-1@82.5-103 | 426(500-1)@106-142 | 440-114@175-200.5 | 426(500-141)@205-244",
                       "530.7 LNAV@24.5-41.5 | MDA@45.5-59 | 460-1@82.5-103 | 446(500-1)@106-142 | 460-138@173.5-200.5 | 446(5008-13@210.5-239.5 | )@244-248 | REILRwy8L@260.5-295.5"],
                      prose: "TDZE 14 LP MDA 440-1 LNAV MDA 460-1")
        let lnav = r.minima?.rows.first { $0.kind == .lnav }
        XCTAssertEqual(lnav?.values[.d]?.altitudeFtMSL, 460)
        XCTAssertEqual(lnav?.values[.d]?.heightAboveFt, 446)
        XCTAssertEqual(lnav?.values[.d]?.visibility?.label, "1⅜ SM")
        let loc = plate(["517.2 CATEGORY@25.5-54 | A@83.5-87 | B@133.5-137 | C@182.5-186 | D@232-235.5",
                       "531.0 S-ILS10@26.5-51 | 1200/18@124.5-155 | 200(2001-2)@161.5-199.5",
                       "543.5 Knots@263.5-281.5",
                       "547.8 S-LOC10@26.5-55.5 | 1460/24@74.5-105 | 460(5020-1@117.5-143 | )@146-150 | 1460/45@174.5-205 | 460(500-78)@212.5-247.5"],
                        prose: "TDZE 1000 S-ILS 10 1200/18 S-LOC 10 1460/24")
        XCTAssertEqual(names(loc), ["S-ILS 10", "S-LOC 10"])
        XCTAssertEqual(loc.minima?.rows.last?.values[.a]?.visibility?.label, "RVR 2400")
    }

    /// The cell must still agree with itself: a digit is never moved to make a different visibility.
    func testAMovedDigitThatDoesNotMatchTheCellIsNotPutBack() {
        XCTAssertEqual(MinimaValueParser.parse("460-138446(5008-13)")?.visibility?.label, "1⅜ SM")
        XCTAssertNil(MinimaValueParser.parse("460-112446(5008-13)"))
    }

    // MARK: notes

    private func change(_ kind: PlateMinima.Kind, prose: String) -> MinimaSolver.AltimeterChange? {
        let r = plate(["499.5 CATEGORY@23.5-54 | A@83.5-87.5 | B@133.5-137.5 | C@182.5-186.5 | D@231.5-235.5",
                       "510.0 LPV@24-36 | DA@46-55 | 524-34@125-156 | 250(300-34)@161-196",
                       "530.7 LNAV@24.5-41.5 | MDA@45.5-59 | 720-1@126-149 | 446(500-1)@155-191"],
                      prose: "LPV DA 524 LNAV MDA 720 TDZE 274 " + prose)
        guard let m = r.minima, let base = m.rows.first(where: { $0.kind == kind })?.values[.a] else { return nil }
        return MinimaSolver.altimeterChange(m, request: MinimaSolver.Request(kind: kind), base: base)
    }

    /// 00441R22, iOS 27: the 4 of a fraction joined the 60, and the MDA went up by 460 feet.
    func testADigitJoinedToAnIncreaseIsNotShown() {
        let glued = "When local altimeter setting not received, use Jonesboro altimeter setting and increase LPV DA to 578 feet, and all MDAs 460 feet. MISSED APPROACH: Climb to 2700 direct XIHAM and hold."
        XCTAssertNotNil(change(.lnav, prose: glued))
        XCTAssertNil(change(.lnav, prose: glued)?.addFt)
        XCTAssertEqual(change(.lnav, prose: glued)?.altitudeUnread, true)
        XCTAssertEqual(change(.lnav, prose: glued.replacingOccurrences(of: "460", with: "60"))?.addFt, 60)
    }

    /// 05958R22, iOS 27: `increase 1 8LPV and LNAV/VNAV all Cats visibility`. The line went unseen, and its visibility as not raised.
    func testALineJoinedToADigitIsStillNamed() {
        let note = "When local altimeter setting not received use John Glenn Columbus Intl altimeter setting and increase LPV DA to 566 feet and all MDA 60 feet; increase 1 8LPV and LNAV/VNAV all Cats visibility SM, and LNAV Cat C/D visibility 1 4 MISSED APPROACH: Climb to 2700 direct"
        XCTAssertEqual(change(.lpv, prose: note)?.addFt, 42)
        XCTAssertEqual(change(.lpv, prose: note)?.visibilityUnread, true)
    }

    /// 05604R25, iOS 27: `setting: 4increase all MDAs 60 feet`. The whole note was lost and nothing said so.
    func testAnIncreaseJoinedToADigitIsStillANote() {
        let note = "Use Defiance Meml altimeter setting; when not received, use Auburn/Dekalb Exec altimeter setting: 4increase all MDAs 60 feet. MISSED APPROACH: Climb to 3000 direct POKLY and hold."
        XCTAssertEqual(change(.lnav, prose: note)?.addFt, 60)
    }

    func testRunwayAndLineNamesAreNotTakenApart() {
        let text = "Rwy 9L, S-ILS 28R DA to 266 feet, Cats C/D 1000 feet"
        XCTAssertEqual(PlateNoteParser.withSpacesPutBack(text), text)
    }

    /// `below8°C` on iOS 27.
    func testATemperatureLimitJoinedToItsWordIsRead() {
        let text = "For uncompensated Baro-VNAV systems, LNAV/VNAV NA below-22°C or above50°C."
        let notes = PlateNoteParser.notes(inText: text)
        XCTAssertTrue(notes.contains { $0.effect == .baroVNAVTemperatureLimit(minC: -22, maxC: 50) }, "\(notes)")
        XCTAssertEqual(PlateNoteParser.unread(inText: text, notes: notes, hasBaroVNAV: true), [])
    }

    func testANoteThatIsPrintedAndNotReadIsReported() {
        let cold = PlateNoteParser.unread(inText: "For uncompensated Baro-VNAV systems, LNAV/VNAV NA below °C or above °C.",
                                          notes: [], hasBaroVNAV: true)
        XCTAssertTrue(cold.contains { $0.contains("temperature limits") }, "\(cold)")
        let setting = PlateNoteParser.unread(inText: "When local altimeter settingnotreceived, use X", notes: [], hasBaroVNAV: false)
        XCTAssertTrue(setting.contains { $0.contains("altimeter setting") }, "\(setting)")
    }

    // MARK: altimeter notes read out of order

    private typealias Reading = (table: [String], text: String)

    /// What the solver gives for each line, by kind, with the setting of the other airport in use.
    private func remote(_ p: Reading, _ category: PlateMinima.Category = .a, file: StaticString = #filePath,
                        line: UInt = #line) -> [String: MinimaSolver.Solution] {
        guard let m = plate(p.table, prose: p.text).minima else { XCTFail("no table", file: file, line: line); return [:] }
        var out: [String: MinimaSolver.Solution] = [:]
        for row in m.rows {
            out["\(row.kind)"] = MinimaSolver.solve(m, request: .init(category: category, kind: row.kind, remoteAltimeter: true))
        }
        return out
    }

    private func altimeterNote(_ p: Reading) -> String? {
        plate(p.table, prose: p.text).minima?.notes.map(\.text).first { AltimeterRule($0) != nil && !$0.contains("inop") }
    }

    /// 00717IL35. iOS 26.5 returns `SM. and visibility S-LOC 35 Cats C/D to RVR 4500` after the missed approach. The note
    /// ended at `Cats C/D 1 4`, and S-LOC 35 was shown with the RVR 3500 of the table for category C.
    func testANoteWhoseEndIsReadElsewhereWithholdsTheVisibility() {
        let r = remote(Self.kalamazooiOS26, .c)
        XCTAssertEqual(r["localizer"]?.altitudeFtMSL, 1_320)
        XCTAssertNil(r["localizer"]?.visibility)
        XCTAssertEqual(r["ils"]?.altitudeFtMSL, 1_112)
        XCTAssertEqual(altimeterNote(Self.kalamazooiOS26)?.hasSuffix(AltimeterRule.cutMark), true)
    }

    /// iOS 27.3 returns the same note whole. It is not marked as cut, and S-ILS 35 keeps its visibility.
    func testANoteReadWholeIsNotCut() {
        let r = remote(Self.kalamazooiOS27, .c)
        XCTAssertEqual(r["localizer"]?.altitudeFtMSL, 1_320)
        XCTAssertNil(r["localizer"]?.visibility)
        XCTAssertEqual(r["ils"]?.visibility?.label, "RVR 2400")
        XCTAssertEqual(altimeterNote(Self.kalamazooiOS27)?.contains(AltimeterRule.cutMark), false)
    }

    /// 05563R31, both systems. `Baro-VNAV and VDP NA when using Audubon altimeter setting.` is read between `When local
    /// altimeter setting` and `not received`. The note was lost, nothing said so, and the figures were not raised.
    func testANoteWithTheBaroVNAVLimitReadIntoItIsRead() {
        for p in [Self.carrolliOS27, Self.carrolliOS26] {
            let r = remote(p)
            XCTAssertEqual(r["lpv"]?.altitudeFtMSL, 1_515)
            XCTAssertEqual(r["baroVNAV"]?.altitudeFtMSL, 1_515)
            XCTAssertEqual(r["lnav"]?.altitudeFtMSL, 1_600)
            XCTAssertNil(r["lnav"]?.visibility)
        }
    }

    /// 06554R33, both systems: the same fault, and here every visibility goes up.
    func testANoteWithTheLimitReadIntoItWithholdsTheVisibilities() {
        for p in [Self.hutchinsoniOS27, Self.hutchinsoniOS26] {
            let r = remote(p)
            XCTAssertEqual(r["lpv"]?.altitudeFtMSL, 1_354)
            XCTAssertEqual(r["baroVNAV"]?.altitudeFtMSL, 1_391)
            XCTAssertEqual(r["lnav"]?.altitudeFtMSL, 1_500)
            for kind in ["lpv", "baroVNAV", "lnav"] { XCTAssertNil(r[kind]?.visibility, kind) }
        }
    }

    /// 05008IL10, both systems: `When local altimeter setting not recieved, procedure NA.`
    func testANoteWithAMisspellingStillForbidsTheProcedure() {
        for p in [Self.christianstediOS27, Self.christianstediOS26] {
            let r = remote(p)
            XCTAssertNotNil(r["ils"]?.notAuthorised)
            XCTAssertNil(r["ils"]?.altitudeFtMSL)
            XCTAssertNotNil(r["localizer"]?.notAuthorised)
        }
    }

    func testTheSpellingsOfTheCycleAreRead() {
        for received in ["received", "recieved", "recevied"] {
            for altimeter in ["altimeter", "alitmeter", "alimeter", "altimiter", "atimeter"] {
                for increase in ["increase", "incease", "increse"] {
                    let note = "When local \(altimeter) setting not \(received), use Audubon \(altimeter) setting and \(increase) all MDAs 80 feet."
                    XCTAssertEqual(change(.lnav, prose: note)?.addFt, 80, note)
                }
            }
        }
    }

    /// `Baro-VNAV … NA when using X altimeter setting`, as printed on 05024R7, 05785R36, 05908R35, 00345R11 and 06104R18.
    func testABaroVNAVLimitIsReadThroughLooseDigitsAndSpellings() {
        for text in ["Baro-VNAV 3 4 NA with Lexington altimeter setting.", "Baro-VNAV and VDP NA when using DXR altimeter.",
                     "Baro/VNAV NA when using MBS Intl altimeter setting.", "Baro-VNAV and VDP NA when using BDN alitmeter setting.",
                     "Baro-VNAV and 4 MISSED APPROACH: VDP NA when using Kansas City Downtown/Wheeler Fld altimeter setting."] {
            XCTAssertNotNil(PlateNoteParser.baroVNAVAltimeterLimit(text), text)
        }
        for text in ["For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -16°C or above 54°C. When local altimeter setting not received, use X altimeter setting.",
                     "Baro-VNAV NA. When local altimeter setting not received, use X altimeter setting."] {
            XCTAssertNil(PlateNoteParser.baroVNAVAltimeterLimit(text), text)
        }
    }

    /// 06049R7, both systems: the missed approach is read in before `procedure NA`, so the pilot is told to use the plate.
    /// 00266RRZ12 speaks of the weather, and a note on lights raises no altitude: nothing is missing there.
    func testANoticeIsGivenOnlyWhereAnAltimeterNoteIsPrinted() {
        func told(_ text: String) -> Bool {
            !PlateNoteParser.unread(inText: text, notes: [], hasBaroVNAV: false).isEmpty
        }
        XCTAssertTrue(told("Obtain local altimeter setting on CTAF; when not received, MISSED APPROACH: Climb to 1700 direct TOZTU and hold. procedure NA."))
        XCTAssertTrue(told("When local altimeter setting not recieved, use X altimeter setting and increase all MDAs 60 feet."))
        XCTAssertFalse(told("When local weather not received, procedure NA."))
        XCTAssertFalse(told("For inop ALS, increase S-ILS all Cats visibility to 1 SM. Circling NA at night."))
    }

    // MARK: limits on when a line may be flown

    /// Every advisory on each line of a small table, by kind, with the plate's own words as its notes.
    private func advisories(_ prose: String, remoteAltimeter: Bool = false) -> [String: [String]] {
        let r = plate(["499.5 CATEGORY@23.5-54 | A@83.5-87.5 | B@133.5-137.5 | C@182.5-186.5 | D@231.5-235.5",
                       "510.0 LPV@24-36 | DA@46-55 | 524-34@125-156 | 250(300-34)@161-196",
                       "520.0 LNAV/VNAV@24-50 | DA@52-60 | 624-1@125-156 | 350(400-1)@161-196",
                       "530.7 LNAV@24.5-41.5 | MDA@45.5-59 | 720-1@126-149 | 446(500-1)@155-191",
                       "541.0 CIRCLING@24.5-52 | 780-1@77-100 | 506(600-1)@104-140 | 780-1@176-199 | 506(600-1)@203-239"],
                      prose: "LPV DA 524 LNAV/VNAV DA 624 LNAV MDA 720 CIRCLING 780 TDZE 274 " + prose)
        guard let m = r.minima else { return [:] }
        XCTAssertEqual(m.rows.map(\.kind), [.lpv, .baroVNAV, .lnav, .circling], "\(r.refusals)")
        var out: [String: [String]] = [:]
        for row in m.rows {
            let s = MinimaSolver.solve(m, request: .init(kind: row.kind, remoteAltimeter: remoteAltimeter, temperatureC: 15))
            out["\(row.kind)"] = s?.advisories
        }
        return out
    }

    /// 05824R13 and 05824R31 print `N/A` where the others print `NA`.
    func testABaroVNAVLimitPrintedWithASlashIsRead() {
        let a = advisories("When local altimeter setting not received, use Palacios altimeter setting and increase all DA 63 feet and all MDA 80 feet; increase LNAV visibility Cat C  1 4 mile. VDP and Baro-VNAV N/A when using Palacios altimeter setting. MISSED APPROACH: Climb to 2000 direct LEMUR and hold.",
                           remoteAltimeter: true)
        XCTAssertEqual(a["baroVNAV"], ["Baro-VNAV NA when using Palacios altimeter setting."])
        XCTAssertEqual(a["lpv"], [])
    }

    /// 05147R32 names one setting and has no note about a missing one, so there is no switch for the limit to wait on.
    func testABaroVNAVLimitIsShownWhereThePanelHasNoAltimeterSwitch() {
        let limit = "Baro-VNAV NA when using Sacramento Intl altimeter setting."
        let a = advisories(limit + " Use SMF altimeter setting. Procedure NA for arrivals at VACIA.")
        XCTAssertEqual(a["baroVNAV"], [limit])
        XCTAssertEqual(a["lnav"], [])
        // With a switch, the limit still waits for it.
        XCTAssertEqual(advisories(limit + " When local altimeter setting not received, use Sacramento Intl altimeter setting and increase all DA 63 feet and all MDA 80 feet.")["baroVNAV"], [])
    }

    /// 06818R34 and 06006R10.
    func testALineThatIsNAWithAnotherAltimeterSettingSaysSo() {
        let two = "LNAV and Circling minimums NA when using Hill City altimeter setting."
        let a = advisories("LNAV/VNAV NA below -19°C or above 54°C. " + two + " 25331 RNAV (GPS) RWY 34")
        XCTAssertEqual(a["lnav"], [two])
        XCTAssertEqual(a["circling"], [two])
        XCTAssertEqual(a["lpv"], [])
        let one = "LNAV/VNAV NA when using Mc Ghee Tyson altimeter setting."
        XCTAssertEqual(advisories(one)["baroVNAV"], [one])
        XCTAssertEqual(advisories(one)["lnav"], [])
    }

    /// 05372R23, both systems, and 06494R4R on iOS 27: five notices each. The panel showed four, and the one about the
    /// notes was the last.
    func testTheNoticesAboutNotesComeFirst() {
        for (p, words) in [(Self.shelbyiOS27, "altimeter setting is not received"), (Self.shelbyiOS26, "altimeter setting is not received"),
                           (Self.chandleriOS27, "temperature limits")] {
            let r = plate(p.table, prose: p.text)
            XCTAssertGreaterThan(r.refusals.count, 4)
            XCTAssertTrue(r.refusals.prefix(2).contains { $0.contains(words) }, "\(r.refusals)")
        }
    }

    /// 06731R17 and 06929R31.
    func testANightRestrictionIsReadThroughLooseWords() {
        for text in ["Procedure NA and hold. at night. PNC ASOS 134.075", "DME/DME RNP-0.3 NA. Procedure NA 4 at night. When local"] {
            XCTAssertEqual(advisories(text)["lpv"], ["Procedure NA at night"], text)
        }
        // Nothing is read across another restriction.
        XCTAssertEqual(advisories("Procedure NA for arrivals at SALER. Circling Rwy 4, 14 NA at night.")["lpv"], [])
        let far = "Procedure NA climbing left turn to 5000 direct FIRET and hold, continue climb-in-hold to 5000 at night."
        XCTAssertTrue(PlateNoteParser.unread(inText: far, notes: [], hasBaroVNAV: false).contains { $0.contains("at night") })
    }

    /// 00601R22 lost `LPV and LNAV/VNAV all Cats visibility to 7/8`, and 00804RY28 `LNAV`. The FAA table was used for them.
    func testAnInoperativeNoteThatLostALineNameIsAboutEveryLine() {
        let thomasville = "For inop ALS, increase A 4 1 SM, and LNAV Cat C/D visibility to 1  8 SM."
        let baltimore = "For inop ALS, increase LNAV/VNAV all Cats visibility to RVR 4000 A COLUM and hold. Cats C and D visibility to RVR 5500."
        for kind in [PlateMinima.Kind.lpv, .baroVNAV, .lnav] {
            XCTAssertTrue(PlateNoteParser.inoperativeNote(thomasville, mayConcern: kind), "\(kind)")
            XCTAssertTrue(PlateNoteParser.inoperativeNote(baltimore, mayConcern: kind), "\(kind)")
        }
        // 00666R28 keeps its line name, and a whole note still leaves the other lines alone.
        for whole in ["For inop ALS, increase LNAV A5 TAREE and hold. Cats A/B visibility to 1 SM.",
                      "For inop ALS, increase LNAV Cats A and B visibility to 1 SM, Cats C and D to 1 1 2 SM."] {
            XCTAssertFalse(PlateNoteParser.inoperativeNote(whole, mayConcern: .lpv), whole)
        }
    }

    /// 05005IL10, 00640R32, 00058R4R, 00450R34, 00026R26L, 05779R15 and 00233R18.
    func testALimitUnderAConditionIsShownOnTheLinesItNames() {
        let all: Set = ["lpv", "baroVNAV", "lnav", "circling"]
        let cases: [(String, String, Set<String>)] = [
            ("Circling NA north of Rwy 10-28. Procedure NA when control tower closed. AL-5005 (FAA)", "Procedure NA when control tower closed.", all),
            ("When control tower closed, LPV and LNAV/VNAV NA; increase LNAV all Cats visibility to 1 mile. MALSR",
             "When control tower closed, LPV and LNAV/VNAV NA; increase LNAV all Cats visibility to 1 mile.", ["lpv", "baroVNAV", "lnav"]),
            ("When vessels taller than 144 feet present, LPV and LNAV/VNAV NA. ALSF-2",
             "When vessels taller than 144 feet present, LPV and LNAV/VNAV NA.", ["lpv", "baroVNAV"]),
            ("Procedure NA when restricted area R-5206 is active. MISSED", "Procedure NA when restricted area R-5206 is active.", all),
            ("LNAV procedure NA during simultaneous operations. DME", "LNAV procedure NA during simultaneous operations.", ["lnav"]),
            ("When VGSI inoperative, straight-in minimums NA at night. DME", "When VGSI inoperative, straight-in minimums NA at night.",
             ["lpv", "baroVNAV", "lnav"]),
            // The rest of the sentence was read elsewhere: what is known is shown, and that it goes on.
            ("Procedure NA when restricted 3 direct FEHXE and hold, continue climb-in-hold to 4000.", "Procedure NA when restricted …", all)]
        for (text, shown, kinds) in cases {
            let a = advisories(text)
            XCTAssertEqual(a.count, 4)
            for (kind, given) in a { XCTAssertEqual(given, kinds.contains(kind) ? [shown] : [], "\(kind): \(text)") }
        }
    }

    /// The altimeter note, the temperature limit, the VDP, the use of a HUD and the plan view have `NA when` of their own.
    func testOtherWordsBeforeNAAreNoLimitOnALine() {
        for text in ["VDP NA when using DYS altimeter setting.", "Baro VNAV NA when using DYS altimeter setting.",
                     "* RVR 1800 authorized with use of FD or AP or HUD to DA (NA when using Philadelphia Intl altimeter setting).",
                     "When local altimeter setting not received, procedure NA, except for operators with approved weather reporting service.",
                     "307/30 CW 320/30 (NoPT) NA when R-6903 active.", "UVICA terminal route not authorized when W-289 active.",
                     "For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -15°C or above 43°C."] {
            XCTAssertEqual(PlateNoteParser.conditionalLimits(text), [], text)
            XCTAssertFalse(PlateNoteParser.hasUnreadLimit(text), text)
        }
        // 00987R1R: the missed approach is read in between the line and `NA`.
        XCTAssertTrue(PlateNoteParser.hasUnreadLimit("LNAV procedure Climb to 3600 direct NA during simultaneous operations."))
    }

    private static let kalamazooiOS27 = (table: [
        "499.4 CATEGORY@135.5-166 | A@196-200 | B@246.5-250.5 | C@295.5-299.5 | D@345-349",
        "512.1 S-ILS@138-153.5 | 35*@155.5-166 | 1070/24@239.5-270 | 200(200-12)@275-312",
        "518.4 354°@114.5-130",
        "531.1 S-LOC35@138-166.5 | 1260/24@188-219 | 390(400-12)@224-261 | 1260/35@282.5-313.5 | 390(400-58)@320-359.5",
        "546.9 CIRCLING@137.5-164 | 1340-1@192.5-216.5 | 466@225.5-236 | (500-1)@238-260.5 | 61865(6700-02-2)@280.5-315.5 | 61865(6700-0-212144@327-362.5 | )@364.5-367.5"],
        text: "KALAMAZOO, MICHIGAN AL-717 (FAA) 26358 LOC/DME I-AZO APP CRS 110.9 Rwy Ldg TDZE 6952 870 ILS or LOC RWY 35 354° Chan 46 Apt Elev KALAMAZOO/BATTLE CREEK INTL 874 (AZO) ADF required. DME required for LOC only. RADAR required for procedure entry. MISSED APPROACH: Climb T Circling Rwy 5, 9, 23, 27 NA at night. When local altimeter setting not received, A NA use BTL altimeter setting: increase S-ILS 35 DA to 1112 feet; increase all MDAs 60 feet and Circling visibility Cats C/D  1 4 SM.and visibility S-LOC 35 Cats C/D to RVR 4500 * RVR 1800 authorized with use of FD or AP or HUD to DA (NA when using BTL altimeter setting). MALSR to 2000 then climbing left turn to 2800 direct AUSTN A5 LOM/I-AZO 6.9 DME and hold. ATIS  127.25 GREAT LAKES APP CON 121.2 239.25 KALAMAZOO TOWER (CTAF) L118.3 257.875 GND CON  121.9  UNICOM 122.95 LOCALIZER 110.9 I-AZO Chan 46 996 EC-1, 24 DEC 2026 to 21 JAN 2027 LOM/IAF AUSTN 371 AZ I-AZO 6.9 6000 2800 354° (6.3) (IF) STRKR I-AZO 13.2 RADAR ZEXOS I-AZO 2.9 174° 129° 309° 174° 354° M S A A Z 2 5 N M 3000 EC-1, 24 DEC 2026 to 21 JAN 2027 ELEV 874 D TDZE 870 17 P 23 P 0.7% UP 3438 X 100 TWR P 5 9 2800 X 60 0.4% UP 27 6952 X 150 A5 P 35 HIRL Rwy 17-35 L REIL Rwys 5, 17 and 23 L MIRL Rwys 5-23 and 9-27 L KALAMAZOO, MICHIGAN Amdt 25A 24DEC26 2000 2800  AZ AZ LOM AUSTN I-AZO 6.9 6000 ZEXOS I-AZO I-AZO 2.9 1.3 2680 Remain 174° within 10 NM 354° 2800 GS 3.00° 2800 1400 TCH 45 1.5 NM  4 NM CATEGORY  A B C D S-ILS 35 * 1 1070/24 200 (200- ) 2 354° S-LOC 35 1260/24 3")
    private static let kalamazooiOS26 = (table: [
        "499.4 CATEGORY@135.5-166 | A@196-200 | B@246.5-250.5 | C@295.5-299.5 | D@345-349",
        "512.1 S-ILS@138-153.5 | 35*@155.5-166 | 1070/24@239.5-270 | 200(200-12)@275-312",
        "518.4 354°@114.5-130",
        "531.1 S-LOC35@138-166.5 | 1260/24@188-219 | 390(400-12)@224-263.5 | 1260/35@282.5-313.5 | 390(400-58)@320-359.5",
        "546.9 CIRCLING@137.5-164 | 1340-1@192.5-216.5 | 466@225.5-236 | (500-1)@238-260.5 | 61865(6700-02-2)@280.5-315.5 | 61865(6700-0-212144@327-362.5 | )@364.5-367.5"],
        text: "KALAMAZOO, MICHIGAN AL-717 (FAA) 26358 LOC/DME I-AZO APP CRS 110.9 Rwy Ldg TDZE 6952 870 ILS or LOC RWY 35 354° Chan 46 Apt Elev KALAMAZOO/BATTLE CREEK INTL 874 (AZO) ADF required. DME required for LOC only. RADAR required for procedure entry. MISSED APPROACH: Climb T Circling Rwy 5, 9, 23, 27 NA at night. When local altimeter setting not received, A NA use BTL altimeter setting: increase S-ILS 35 DA to 1112 feet; increase all MDAs 60 feet and Circling visibility Cats C/D  1 4 * RVR 1800 authorized with use of FD or AP or HUD to DA (NA when using BTL altimeter setting). MALSR to 2000 then climbing left turn to 2800 direct AUSTN A5 SM. and visibility S-LOC 35 Cats C/D to RVR 4500 LOM/I-AZO 6.9 DME and hold. ATIS  127.25 GREAT LAKES APP CON KALAMAZOO TOWER 121.2 239.25 (CTAF) L 118.3 257.875 GND CON  121.9  UNICOM 122.95 LOCALIZER 110.9 I-AZO Chan 46 996 EC-1, 24 DEC 2026 to 21 JAN 2027 LOM/IAF AUSTN 371 AZ I-AZO 6.9 6000 2800 354° (6.3) (IF) STRKR I-AZO 13.2 RADAR ZEXOS I-AZO 2.9 174° 1 2  9 ° 3 0  9 ° 174° 354° M S A A Z 2 5 N M 3000 EC-1, 24 DEC 2026 to 21 JAN 2027 ELEV 874 D TDZE 870 1 7 P 23 P 0. 7% UP 3438 X 100 TWR P 5 9 2800 X 60 0.4% UP 27 6952 X 150 A5 P 3 5 HIRL Rwy 17-35 L REIL Rwys 5, 17 and 23 L MIRL Rwys 5-23 and 9-27 L KALAMAZOO, MICHIGAN Amdt 25A 24DEC26 2000 2800  AZ AZ LOM AUSTN I-AZO 6.9 6000 ZEXOS I-AZO I-AZO 2.9 1.3 2680 Remain 1 7  within 10 NM 4 ° 354° 2800 GS 3.00° 2800 1400 TCH 45 1.5 NM  4 NM CATEGORY  A B C D S-ILS 35 * 1 1070/24 200 (200- ) 2 354° S")
    private static let carrolliOS27 = (table: [
        "496.8 CATEGORY@136-166.5 | A@196-200 | B@246-250 | C@295-299 | D@344.5-348.5",
        "506.5 LPV@137-148.5 | DA@153.5-161.5 | 1453-1@214.5-239.5 | 250(300-1)@243-279 | NA@342-350.5",
        "519.0 LNAV/DA@135.5-167.5 | 1453-1250(300-1)@216-279.5 | NA@342-351",
        "524.0 VNAV@136-154.5",
        "534.0 LNAVMDA@135-168 | 1520-1@216-242 | 317(400-1)@245.5-282 | NA@342.5-352",
        "541.3 1@305.5-309",
        "548.5 CIRCLING@138-165 | 1740-1@191.5-216 | 536(600-1)@219.5-255 | 71769(8800-0-22144)@277.5-318.5 | NA@343-351"],
        text: "CARROLL, IOWA AL-5563 (FAA) 26134 CH WAAS 49130 APP CRS  Rwy Ldg TDZE 315° W31A Apt Elev 5506 1203 1204 RNAV (GPS) RWY 31 ARTHUR N NEU (CIN) RNP APCH - GPS. T For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -17°C or above 54°C. MISSED APPROACH: Climb to When local altimeter setting Baro-VNAV and VDP NA when using Audubon altimeter setting. A 3000 direct AMABE and hold. not received, use Audubon altimeter setting: increase LPV DA to 1515 feet; increase LNAV/ 4VNAV DA to 1515 feet and increase all MDAs 80 feet and visibility Cat C  1 SM. AWOS-3 118.025  MINNEAPOLIS CENTER 134.0 288.3 UNICOM 122.8 (CTAF) L 4 NM 135° 315° AMABE 3 0 N M NC-3, 24 DEC 2026 to 21 JAN 2027 RW31 1266 YUGVU 2 NM to RW31 O H G I C t o 3000 225° COHGI 225° 045° COHGI I G H O C 045° 3000 t o 3100 1 0 N M T) P o N ( I G H O C t o 3 0 N M (FAF) DOXNO 3000 315° (7) NC-3, 24 DEC 2026 to 21 JAN 2027 (IF/IAF) COHGI 135° 315° 4 NM ELEV 1204 13 P P 3 3000  AMABE VGSI and RNAV glidepath not coincident (VGSI Angle 3.00/TCH 29). YUGVU 2 NM to 0.9 NM to RW31 RW31 RW31 COHGI DOXNO 3000 315° 3000 1860 135° 4 NM Holding Pattern 3000 315° GP 3.00° TDZE 1203 21 3301 X 60 P 5506 X 100 31 315° MIRL Rwys 13-31 and 3-21 L CIRCLING  1740-1 536 (600-1)  REIL Rwys 3, 13, 21 and 31 L 1 1980-2 4 1 776 (800-2 ) 4 NA CARROLL, IOWA (CIN) ARTHUR N NEU Amdt 1D 14MAY26 42°03'N-94°47'W RNAV (GPS) RWY 31 TCH 40 0.9 NM 1.1 NM  3.5 NM 7 NM P CATEGORY A B C D LPV DA 1453-1 250 (300-1) NA LNAV/ VNAV DA  1453-1 250 (300-1) NA LNAV MDA  ")
    private static let carrolliOS26 = (table: [
        "496.8 CATEGORY@136-166.5 | A@196-200 | B@246-250 | C@295-299 | D@344.5-348.5",
        "506.5 LPV@137-148.5 | DA@153.5-161.5 | 1453-1@214.5-239.5 | 250(300-1)@243-279 | NA@342-350.5",
        "519.0 LNAV/DA@135.5-167.5 | 1453-1250(300-1)@216-279.5 | NA@342-351",
        "524.0 VNAV@136-154.5",
        "534.0 LNAVMDA@135-168 | 1520-1@216-242 | 317(400-1)@245.5-282 | NA@342.5-352",
        "541.3 1@305.5-309",
        "548.5 CIRCLING@138-165 | 1740-1@191.5-216 | 536(600-1)@219.5-255 | 71769(8800-0-22144)@277.5-318.5 | NA@343-351"],
        text: "CARROLL, IOWA AL-5563 (FAA) 26134 CH WAAS 49130 APP CRS  Rwy Ldg TDZE 315° W31A Apt Elev 5506 1203 1204 RNAV (GPS) RWY 31 ARTHUR N NEU (CIN) RNP APCH - GPS. T For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -17°C or above 54°C. MISSED APPROACH: Climb to When local altimeter setting Baro-VNAV and VDP NA when using Audubon altimeter setting. A 3000 direct AMABE and hold. not received, use Audubon altimeter setting: increase LPV DA to 1515 feet; increase LNAV/ 4 VNAV DA to 1515 feet and increase all MDAs 80 feet and visibility Cat C  1 SM. AWOS-3 118.025  MINNEAPOLIS CENTER 134.0 288.3 UNICOM 122.8 (CTAF) L 4 NM 135° 315° AMABE 3 0 N M C O H G I t o 3000 COHGI 0 4  5 ° 0 4  5 ° 3100 NC-3, 24 DEC 2026 to 21 JAN 2027 RW31 1266 YUGVU 2 NM to RW31 5 ° 2 2  COHGI 3000 1 0 N M 5 ° 2 2  I G H O C t o T ) P o N ( I G H O C t o 3 0 N M (FAF) DOXNO 3000 315° ( 7) NC-3, 24 DEC 2026 to 21 JAN 2027 (IF/IAF) COHGI 135° 315° 4 NM 3000  AMABE VGSI and RNAV glidepath not coincident (VGSI Angle 3.00/TCH 29). YUGVU 2 NM to 0.9 NM to RW31 RW31 RW31 COHGI DOXNO 3000 315° 3000 1860 135° 4 NM Holding Pattern 3000 315° GP 3.00° ELEV 1204 1 3 P P 3 TDZE 1203 2 1 3301 X 60 P 5506 X 100 3 1 315° MIRL Rwys 13-31 and 3-21 L CIRCLING  1740-1 536 (600-1)  REIL Rwys 3, 13, 21 and 31 L 1 1980-2 4 1 776 (800-2 ) 4 NA CARROLL, IOWA (CIN) ARTHUR N NEU Amdt 1D 14MAY26 42°03'N-94°47'W RNAV (GPS) RWY 31 TCH 40 0.9 NM 1.1 NM  3.5 NM 7 NM P CATEGORY A B C D LPV DA 1453-1 250 (300-1) NA LNAV/ VNAV DA  1453-1 250")
    private static let hutchinsoniOS27 = (table: [
        "482.2 CATEGORY@136-166.5 | A@196-200 | B@246-250 | C@295-299 | D@344.5-348.5",
        "496.2 LPV@136-147 | DA@160-168.5 | 1312-34@214.5-242 | 250(300-34)@246.5-282 | NA@342-350.5",
        "508.9 LNAV/@136-159",
        "515.4 VNAV@136-154.5 | DA@160.5-169.5 | 1349-78@214.5-242.5 | 287(300-78)@246.5-282.5 | NA@342-351",
        "530.2 LNAVMDA@136-169.5 | 1440-1@217.5-243 | 378(400-1)@245.5-282 | NA@342-351",
        "542.2 1580-1@186.5-212.5 | 1600-1@236-262 | 1740-2@285-310.5",
        "549.2 CIRCLING@136.5-164 | 518(600-1)@181.5-217 | 538(600-1)@231-266.5 | 678(700-2)@280.5-316 | NA@342-350"],
        text: "HUTCHINSON, MINNESOTA AL-6554 (FAA) 26162 WAAS APP CRS  CH 86322 Rwy Ldg TDZE 329° W33A Apt Elev 4000 1062 1062 RNAV (GPS) RWY 33 HUTCHINSON MUNI/BUTLER FLD (HCD) RNP APCH - GPS. T For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -17°C or above 54°C. MISSED APPROACH: Climb to When local altimeter setting Baro-VNAV and VDP NA when using GYL altimeter setting. A not received, use GYL altimeter setting and increase LPV DA to 1354 feet and all visibilities 3100 direct PUBBI and hold. 1 8 SM; increase LNAV/VNAV DA to 1391 feet and all visibilities  1 8 SM; increase all MDAs 60 feet and LNAV visibility Cat C  1 4 SM. AWOS-3 118.525  MINNEAPOLIS CENTER  127.1 290.2 GCO 121.725 UNICOM (CTAF)122.8 L MISSED APCH FIX 4 NM 148° 328° PUBBI RW33 CUNGI 1.6 NM to RW33 (FAF) NOYRI NC-1, 24 DEC 2026 to 21 JAN 2027 S A M R W 3 3 2 5 N M 2800 15 ELEV P 1062 TDZE 1062 2700 329° (6.9) (IF/IAF) WOBGI 3000 NoPT 004° (IAF) BEEGR 149° (8.2) 329° 4 NM 6000 HOLD 3000 3000 NoPT 277° (27.4) (IAF) WULEP Procedure NA for arrivals at WULEP on V456 northbound. NC-1, 24 DEC 2026 to 21 JAN 2027 3100  4000 X 75 PUBBI CUNGI 1.6 NM to RW33 1.1 NM to RW33 RW33 1600 NOYRI 2700 329° 2700 4 NM WOBGI Holding Pattern 149° 329° 6000 3000 GP 3.00° TCH 40 1.1 NM 0.5 3.4 NM 6.9 NM CATEGORY  A B C D LPV DA 1312-3 4 250 (300- )3 4 NA P LNAV/ VNAV DA 1349-7 8 287 (300- )7 8 NA 33 329° LNAV MDA 1440-1 378 (400-1) NA MIRL Rwy 15-33 L REIL Rwys 15 and 33 L HUTCHINSON, MINNESOTA Orig-D 11JUN26 CIRCLING 1580-1 518 (600-1) 44")
    private static let hutchinsoniOS26 = (table: [
        "482.2 CATEGORY@136-166.5 | A@196-200 | B@246-250 | C@295-299 | D@344.5-348.5",
        "496.2 LPV@136-147 | DA@160-168.5 | 1312-34@214.5-242 | 250(300-34)@246.5-284.5 | NA@342-350.5",
        "508.9 LNAV/@136-159",
        "515.2 VNAV@136-154.5 | DA@160.5-169.5 | 1349-78@214.5-242.5 | 287(300-78)@246.5-285 | NA@342-351",
        "530.2 LNAVMDA@136-169.5 | 1440-1@217.5-243 | 378(400-1)@245.5-282 | NA@342-351",
        "542.2 1580-1@186.5-212.5 | 1600-1@236-262 | 1740-2@285-310.5",
        "549.2 CIRCLING@136.5-164 | 518(600-1)@181.5-217 | 538(600-1)@231-266.5 | 678(700-2)@280.5-316 | NA@342-350"],
        text: "HUTCHINSON, MINNESOTA AL-6554 (FAA) 26162 WAAS APP CRS  CH 86322 Rwy Ldg TDZE 329° W33A Apt Elev 4000 1062 1062 RNAV (GPS) RWY 33 HUTCHINSON MUNI/BUTLER FLD (HCD) RNP APCH - GPS. T For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -17°C or above 54°C. MISSED APPROACH: Climb to When local altimeter setting Baro-VNAV and VDP NA when using GYL altimeter setting. A not received, use GYL altimeter setting and increase LPV DA to 1354 feet and all visibilities 3100 direct PUBBI and hold. 1 8 SM; increase LNAV/VNAV DA to 1391 feet and all visibilities  1 8 SM; increase all MDAs 60 feet and LNAV visibility Cat C  1 4 SM. AWOS-3 118.525  MINNEAPOLIS CENTER  127.1 290.2 GCO 121.725 UNICOM (CTAF) 122.8 L MISSED APCH FIX 4 NM 148° 328° PUBBI RW33 CUNGI 1.6 NM to RW33 (FAF) NOYRI NC-1, 24 DEC 2026 to 21 JAN 2027 S A M R W 3 3 2 5 N M 2800 1 5 ELEV P 1062 TDZE 1062 2700 329° ( 6. 9) (IF/IAF) WOBGI 3000 NoP T 004° (IAF) BEEGR 149° ( 8. 2) 329° 4 NM 6000 HOLD 3000 3 0  0 0  N o  P T 2 7  7 ° ( 2 7 . 4 ) (IAF) WULEP Procedure NA for arrivals at WULEP on V456 northbound. NC-1, 24 DEC 2026 to 21 JAN 2027 3100  4000 X 75 PUBBI CUNGI 1.6 NM to RW33 1.1 NM to RW33 RW33 1600 NOYRI 2700 3 2  9 ° 2700 4 NM WOBGI Holding Pattern 149° 329° 6000 3000 GP 3.00° TCH 40 1.1 NM 0.5 3.4 NM 6.9 NM CATEGORY  A B C D LPV DA 1312- 3 4 250 (300- ) 3 4 NA P LNAV/ VNAV DA 1349- 7 8 287 (300- ) 7 8 NA 3 3 329° LNAV MDA 1440-1 378 (400-1) NA MIRL Rwy 15-33 L REIL Rwys 15 and 33 L HUTCHINSON, MINNESOTA Orig-D 11JU")
    private static let christianstediOS27 = (table: [
        "499.6 CATEGORY@24.5-58 | A@84-88.5 | B@134.5-139 | C@183.5-188 | D@233-237.5",
        "513.1 S-ILS10@26.5-51 | 374-12@127.5-151 | 301(400-12)@156.5-196 | REILRwy28@263-298.5",
        "521.3 HIRL@263.5-277.5 | Rwy10-28L@280-313.5",
        "531.1 S-LOC10@26.5-55 | 580-12@79.5-103 | 507(600-12)@107.5-145.5 | 580-1@182-203 | 507(600-1)@206.5-242.5 | FAFtoMAP6.2NM@288-340",
        "547.6 CIRCLING@26.5-53 | 50758(600-01-1)@68-103 | 52670(600-01-1)@118.5-153.5 | 64772(700-013-1434@164.5-199.5 | )@201.5-204.5 | 64772(700-02-2)@217.5-252 | MKinn:oStesc@260.5-281.5 | 66:102@284-296.5 | 49:008@302-314.5 | 31:2006@320-332.5 | 21:5209@337.5-350.5 | 21:8004@355.5-368.5"],
        text: "CHRISTIANSTED, VIRGIN ISLANDS AL-5008 (FAA) LOC I-STX 109.5 APP CRS 097°  Rwy Ldg TDZE Apt Elev 9002 73 73 RADAR or DME required. 26358 ILS or LOC RWY 10 HENRY E ROHLSEN (STX)(TISX) MALSR MISSED APPROACH: Climb to 800 A5 then climbing left turn to 2400 direct COY VOR/DME and hold, continue climb-in-hold to 2400. T When local altimeter setting not recieved, procedure NA. For inop ALS, 7 increase S-ILS all Cats visibility to  8 SM and increase S-LOC Cat C and 3 D visibility to 1  8 SM. Circling NA north of Rwy 10-28. SAN JUAN CENTER ST. CROIX TOWER 128.65 279.6  (CTAF)118.6 239.3L ATIS  135.65 GND CON 121.7 UNICOM 123.0 077° (IAF) PESTE COY 13 RADAR 2400 to PESTE COY 13 DME 267° (13) 257° R-077 SE-3, 24 DEC 2026 to 21 JAN 2027 277° (CFSCF) x 052° 232° 097° ST CROIX 108.2 COY Chan 19 LOCALIZER 109.5 I-STX PESTE 241 ST M S A S T 2 5 N M 2400 SE-3, 24 DEC 2026 to 21 JAN 2027 ELEV 73 D TDZE 73 VGSI and ILS glidepath not coincident (VGSI Angle 3.00/TCH 73). Remain within 10 NM 277° 2200 097° GS 3.00° TCH 59 2100 PESTE COY 13 RADAR 2400 2100 COY 8.3 800  COY 6.9 2400 COY 4.8 NM 1.4 NM CATEGORY  A B C D S-ILS 10 1 2 1 374- 301 (400- ) 2 P 10002 X 150 0.4% UP 10 0.6% DOWN TWR A5 097° REIL Rwy 28 HIRL Rwy 10-28 L 28 P S-LOC 10 1 1 580- 507 (600- ) 2 2 580-1 507 (600-1) FAF to MAP 6.2 NM Knots 580-1 600-1 720-1 3 4 CIRCLING 507 (600-1) 527 (600-1) 3 647 (700-1 ) 4 CHRISTIANSTED, VIRGIN ISLANDS Amdt 8 24DEC26 720-2 60 90 647 (700-2) Min:Sec 6:12 4:08 HENRY E ROHLSEN 120 150 180 3:06 2:29 ")
    private static let christianstediOS26 = (table: [
        "499.6 CATEGORY@24.5-58 | A@84-88.5 | B@134.5-139 | C@183.5-188 | D@233-237.5",
        "513.1 S-ILS10@26.5-51 | 374-12@127.5-151 | 301(400-12)@156.5-196 | REILRwy28@263-298.5",
        "521.3 HIRL@263.5-277.5 | Rwy10-28L@280-313.5",
        "531.1 S-LOC10@26.5-55 | 580-12@79.5-103 | 507(600-12)@107.5-145.5 | 580-1@182-203 | 507(600-1)@206.5-242.5 | FAFtoMAP6.2NM@288-340",
        "547.6 CIRCLING@26.5-53 | 50758(600-01-1)@68-103 | 52670(600-01-1)@118.5-153.5 | 64772(700-013-1434@164.5-199.5 | )@201.5-204.5 | 64772(700-02-2)@217.5-252 | MKinn:oStesc@260.5-281.5 | 66:102@284-296.5 | 49:008@302-314.5 | 31:2006@320-332.5 | 21:5209@337.5-350.5 | 21:8004@355.5-368.5"],
        text: "CHRISTIANSTED, VIRGIN ISLANDS AL-5008 (FAA) 26358 LOC I-STX 109.5 APP CRS 097°  Rwy Ldg TDZE Apt Elev 9002 73 73 ILS or LOC RWY 10 HENRY E ROHLSEN (STX)(TISX) RADAR or DME required. MALSR MISSED APPROACH: Climb to 800 T When local altimeter setting not recieved, procedure NA. For inop ALS, 7 increase S-ILS all Cats visibility to  8 SM and increase S-LOC Cat C and 3 D visibility to 1  8 SM. Circling NA north of Rwy 10-28. A5 then climbing left turn to 2400 direct COY VOR/DME and hold, continue climb-in-hold to 2400. SAN JUAN CENTER ST. CROIX TOWER 128.65 279.6  (CTAF) 118.6 239.3 L ATIS  135.65 GND CON 121.7 UNICOM 123.0 (IAF) PESTE COY 13 RADAR 2 4 0 0 t o P E S T E C O Y 1 3 D M E 2 6  7 ° ( 1 3 ) 0 7  7 ° 2 5  7 ° R- 0 7 7 SE-3, 24 DEC 2026 to 21 JAN 2027 2 7  7 ° (CFSCF) x 052° 232° 0 9  7 ° ST CROIX 108.2 COY Chan 19 LOCALIZER 109.5 I-STX PESTE 241 ST M S A S T 2 5 N M 2400 SE-3, 24 DEC 2026 to 21 JAN 2027 VGSI and ILS glidepath not coincident (VGSI Angle 3.00/TCH 73). Remain within 10 NM 2 7  7 ° 2200 0 9  7 ° GS 3.00° TCH 59 2100 PESTE COY 13 RADAR 2400 2100 COY 8.3 800  COY 6.9 2400 COY 4.8 NM 1.4 NM CATEGORY  A B C D S-ILS 10 1 2 1 374- 301 (400- ) 2 ELEV 73 D TDZE P 1 0  0 0  2 X  1 5 0 10 0 . 6 % D O  WN 0 . 4  % U P A5 TWR 097° REIL Rwy 28 HIRL Rwy 10-28 L 73 28 P S-LOC 10 1 1 580- 507 (600- ) 2 2 580-1 507 (600-1) FAF to MAP 6.2 NM Knots 580-1 600-1 720-1 3 4 CIRCLING 507 (600-1) 527 (600-1) 3 647 (700-1 ) 4 CHRISTIANSTED, VIRGIN ISLANDS Amdt 8 24DEC26 720-2 60 90")
    private static let shelbyiOS27 = (table: [
        "482.9 CATEGORY@135-163.5 | A@195.5-199 | B@245.5-249 | C@295-298.5 | D@344.5-348",
        "496.2 LPV@136.5-148 | DA@160-169 | 3799-1@241-266.5 | 356(400-1)@270.5-306.5",
        "509.4 LNAV/@136.5-159.5",
        "513.2 DA@160-168.5 | 3813-1@241-266.5 | 370(400-1)@270.5-306.5",
        "517.4 VNAV@137-157.5",
        "530.4 LNAV@136-152.5 | MDA@155.5-168.5 | 3920-1@192-216.5 | 477(500-1)@220.5-256 | 9320-138@295-315.5 | 477(5)008-13@328.5-353.5",
        "544.9 4020-1@186-212 | 4080-1@236-261.5 | 4100-134@282-313 | 4220-212@331.5-363.5",
        "548.9 CIRCLING@138.5-165.5",
        "552.4 577(600-1)@181-216.5 | 637(700-1)@231-266 | 657(700-134)@278-316 | 777(800-212)@327.5-366",
        "562.7 SHELBY(S@320.5-355.5 | B@358-362.5 | X)@365.5-376"],
        text: "SHELBY, MONTANA AL-5372 (FAA) 26022 WAAS APP CRS  CH 78026 Rwy Ldg TDZE 5005 3443 230° W23A Apt Elev 3443 RNAV (GPS) RWY 23 SHELBY (SBX) RNP APCH - GPS. T Baro-VNAV NA Rwy 23 helicopter visibility reduction below  3 4 SM NA. MISSED APPROACH: Climb to 4300 then For uncompensated Baro-VNAV when using Cut Bank altimeter setting. A climbing right turn to 9000 direct YENUP systems, LNAV/VNAV NA below -21°C or above 54°C. When local and hold, continue climb-in-hold to 9000. . Cut Bank altimeter settingaltimeter setting not received, use AWOS-3PT 128.325  SALT LAKE CITY CENTER 133.4 285.4 UNICOM 122.8(CTAF) L NW-1, 24 DEC 2026 to 21 JAN 2027 CUT BANK CTB 9000 to YENUP 067° (30.8) 5100 230° (7.5) 3546 RW23 (FAF) JIKBO ZIRTA 1.8 NM to RW23 9000 016° (33.1) 7 NM 050° 230° 14000 HOLD 7000 (IF/IAF) YENUP 9000 296° (6.4) WEBVO R W S A M 2 3 2 5 N M 8200 NW-1, 24 DEC 2026 to 21 JAN 2027 ELEV TDZE 3443 3443 230° 23 11 P 5005 X 75 P P 5 0.5% UP 3701 X 60 P 29 BRADZ 4300 9000 YENUP RW23 VGSI and RNAV glidepath not coincident (VGSI Angle 3.00/TCH 32). ZIRTA 1.8 NM to RW23 JIKBO 5100 4060 YENUP 230° 5100 7 NM Holding Pattern 050° 230° 14000 7000 GP 3.00° TCH 45 1.8 NM 3.3 NM  7.5 NM CATEGORY A B C D LPV DA 3799-1 356 (400-1) LNAV/ VNAV DA 3813-1 370 (400-1) LNAV MDA 3920-1 477 (500-1) 3 3 8 477 (500-1 )3920-1 8 MIRL Rwys 5-23 and 11-29 L  SHELBY, MONTANA Amdt 2C 07SEP23 CIRCLING 4020-1 4080-1 577 (600-1) 637 (700-1) 4100-1 3 4 657 (700-1 )3 4 4220-2 1 2 777 (800-2 )1 2 SHELBY (SBX) 48°32'N-111°52'W RNAV (GPS) RWY 23 ")
    private static let shelbyiOS26 = (table: [
        "482.9 CATEGORY@135-163.5 | A@195.5-199 | B@245.5-249 | C@295-298.5 | D@344.5-348",
        "496.2 LPV@136.5-148 | DA@160-169 | 3799-1@241-266.5 | 356(400-1)@270.5-306.5",
        "509.4 LNAV/@136.5-159.5",
        "513.2 DA@160-168.5 | 3813-1@241-266.5 | 370(400-1)@270.5-306.5",
        "517.4 VNAV@137-157.5",
        "530.4 LNAV@136-153 | MDA@155.5-169 | 3920-1@192-217 | 477(500-1)@220.5-256.5 | 9320-138@295-316 | 747(500-138)@328.5-362",
        "544.9 4020-1@186-212 | 4080-1@236-261.5 | 4100-134@282-313 | 4220-212@331.5-363.5",
        "548.9 CIRCLING@138.5-165.5",
        "552.4 577(600-1)@181-216.5 | 637(700-1)@231-266 | 657(700-134)@278-318.5 | 777(800-212)@327.5-368.5",
        "562.7 SHELBY(S@320.5-355.5 | B@358-362.5 | X)@365.5-376"],
        text: "SHELBY, MONTANA AL-5372 (FAA) 26022 WAAS APP CRS  CH 78026 Rwy Ldg TDZE 5005 3443 230° W23A Apt Elev 3443 RNAV (GPS) RWY 23 SHELBY (SBX) RNP APCH - GPS. T Baro-VNAV NA Rwy 23 helicopter visibility reduction below  3 4 SM NA. MISSED APPROACH: Climb to 4300 then For uncompensated Baro-VNAV when using Cut Bank altimeter setting. A climbing right turn to 9000 direct YENUP systems, LNAV/VNAV NA below -21°C or above 54°C. When local and hold, continue climb-in-hold to 9000. . Cut Bank altimeter setting altimeter setting not received, use AWOS-3PT 128.325  SALT LAKE CITY CENTER 133.4 285.4 UNICOM 122.8(CTAF) L NW-1, 24 DEC 2026 to 21 JAN 2027 CUT BANK CTB 9 0 0 0 t o Y E N U P 0 6  7 ° ( 3 0 . 8 ) 5 1  0 0 2 3  ( 7. 5 ) 0 ° 3546 RW23 (FAF) JIKBO ZIRTA 1.8 NM to RW23 9000 016° ( 33. 1) 7 NM 0 ° 0 5  0 ° 2 3  14000 HOLD 7000 (IF/IAF) YENUP 9 0  0 0 2 9  6 ° ( 6 . 4 ) WEBVO R W S A M 2 3 2 5 N M 8200 NW-1, 24 DEC 2026 to 21 JAN 2027 11 P 5 0 . 5 %  U P ELEV TDZE 3443 3443 P 5 0  0 5  X 7 5 3 7 0 1 X 6 0 P 29 P 23 230° BRADZ 4300 9000 YENUP RW23 VGSI and RNAV glidepath not coincident (VGSI Angle 3.00/TCH 32). ZIRTA 1.8 NM to RW23 JIKBO 5100 4060 YENUP 2 3  0 ° 5100 7 NM Holding Pattern 050° 230° 14000 7000 GP 3.00° TCH 45 1.8 NM 3.3 NM  7.5 NM CATEGORY A B C D LPV DA 3799-1 356 (400-1) LNAV/ VNAV DA 3813-1 370 (400-1) LNAV MDA 3920-1 477 (500-1) 3 3 8 477 (500-1 ) 3920-1 8 MIRL Rwys 5-23 and 11-29 L  SHELBY, MONTANA Amdt 2C 07SEP23 CIRCLING 4020-1 4080-1 577 (600-1) 637 (700-1) 4100-1 3 4 657 (700-1 ) 3 4 4220-2 1 2 777 (800-2 ) 1 2 SHELBY (SBX) 48°32'N-111°52'W RNAV (GPS) RWY 23 ")
    private static let chandleriOS27 = (table: [
        "486.5 CATEGORY@23.5-54 | A@84-88 | B@133.5-137.5 | C@182.5-186.5 | D@232-236 | L@277.5-281.5",
        "498.0 LPV@24-35.5 | DA@48-56 | 14904-3@107.5-126 | 250(300-34)@134-168.5 | NA@229.5-238",
        "506.0 038°@276.5-292",
        "509.0 LNAV/@24.5-46.5",
        "513.5 DA@48-56.5 | 1640-118@100-130.5 | 400(400-118)@133-172 | NA@229.5-238.5",
        "517.0 VNAV@24.5-42.5",
        "525.5 1640-811@175-196",
        "532.2 LNAV@24-41 | MDA@43.5-56.5 | 1640-1@80-105.5 | 400(400-1)@109-145 | 400(4008-11@171-199.5 | )@203-207 | NA@229.5-238.5",
        "542.7 1700-1@74.5-99.5 | 1760-1@124-149 | 1760-211@175-197 | REILRwys4Rand22L@261.5-321",
        "549.7 CIRCLING@26.5-53.5 | 457(500-1)@69.5-105 | 517(600-1)@119-154.5 | 517(6002-11@171-198.5 | )@203-206.5 | NA@229.5-238 | MIRL@262.5-276.5 | Rwys4L-22Rand4R-22LL@278.5-347",
        "562.7 CHANDLER,ARIZONA@20-81 | CHANDLER@284-324 | MUNI(C@327-354 | H@357.5-362 | D)@365.5-375.5"],
        text: "CHANDLER, ARIZONA AL-6494 (FAA) 25219 WAAS APP CRS CH 93544 Rwy Ldg TDZE 038° W04A Apt Elev 4870 1240 1243 RNAV (GPS) RWY 4R CHANDLER MUNI (CHD) RNP APCH - GPS. MISSED APPROACH: (Do not exceed 210K until DECTU) Climb T For uncompensated Baro-VNAV systems, LNAV/VNAV to 2200 then climbing right turn to 4000 direct to DECTU and hold. NA below -17°C or above 54°C. ATIS  128.325  PHOENIX APP CON CHANDLER TOWER 126.1 (CTAF) L 123.7 363.0 (S and E) 133.1 (N and W) GND CON 124.4 UNICOM 122.95 PHOENIX PXR Procedure NA for arrivals at PXR VORTAC on V16 and T306 east bound. (IAF) SIZVU 5100 (12.3) 190° 4000 127° (6.9) RW04R 038° SW-4, 24 DEC 2026 to 21 JAN 2027 (IF) DECTU 039° 219° 4 NM (FAF) KEDDU 2900 039° (5.2) (6.9) 4000 310° (IAF) NISIW 5100 STANFIELD TFD M R W 0 4 R 2 S A 5 N M 6200 SW-4, 24 DEC 2026 to 21 JAN 2027 354° (10.8) 4000 DECTU 4000 GP 3.00° KEDDU 2200 2900 039° 038° 2900 1.1 NM to RW04R RW04R DECTU TCH 39 ELEV 1243 TWR 4401 X 75 P 4R P 4L 038° TDZE 1240 22R P 4870 X 75 REIL Rwys 4R and 22L 22L P H MIRL Rwys 4L-22R and 4R-22L L CHANDLER, ARIZONA CHANDLER MUNI (CHD) Amdt 1 02DEC21 33°16'N-111°49'W RNAV (GPS) RWY 4R 5.2 NM 4 NM 1.1 NM CATEGORY  A B C D LPV DA 3 41490- 250 (300- )3 4 NA LNAV/ VNAV DA 1640-1 1 8 400 (400-1 )1 8 NA LNAV MDA 1640-1 400 (400-1) 1 81640-1 1 8400 (400-1 ) NA CIRCLING 1700-1  457 (500-1) 1760-1 517 (600-1) 121760-1 12517 (600-1 ) NA ")
}
