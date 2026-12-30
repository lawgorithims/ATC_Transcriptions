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
}
