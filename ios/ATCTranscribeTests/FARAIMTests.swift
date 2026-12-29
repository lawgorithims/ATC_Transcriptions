import XCTest
@testable import ATCTranscribe

/// The FAR/AIM download: parsing eCFR XML into sections, finding the current AIM on the FAA's
/// publications page, and deciding when what is on the device has been superseded.
///
/// The XML and HTML below are trimmed from the live sources (eCFR 14 CFR Part 91, 2026-11-12, and
/// faa.gov/air_traffic/publications, 2026-11-15), keeping the structures the parser depends on.
final class FARAIMTests: XCTestCase {

    private let part91 = """
    <?xml version="1.0"?>
    <DIV5 N="91" TYPE="PART" VOLUME="2">
    <HEAD>PART 91&#x2014;GENERAL OPERATING AND FLIGHT RULES
    </HEAD>
    <AUTH><HED>Authority:</HED><PSPACE>49 U.S.C. 106(f), 40101.</PSPACE></AUTH>
    <SOURCE><HED>Source:</HED><PSPACE>Docket No. 18334, 54 FR 34292.</PSPACE></SOURCE>
    <DIV9 N="Special Federal Aviation Regulation No. 60" TYPE="APPENDIX">
    <HEAD>Special Federal Aviation Regulation No. 60&#x2014;Air Traffic Control System Emergency Operation</HEAD>
    <P>1. Each person shall, before conducting any operation under the Federal Aviation Regulations, be familiar with all available information.</P>
    </DIV9>
    <DIV6 N="B" TYPE="SUBPART" VOLUME="2">
    <HEAD>Subpart B&#x2014;Flight Rules</HEAD>
    <DIV7 N="" TYPE="SUBJGRP"><HEAD>General</HEAD>
    <DIV8 N="91.103" TYPE="SECTION">
    <HEAD>&#xA7; 91.103 Preflight action.</HEAD>
    <P>Each pilot in command shall, before beginning a flight, become familiar with all available information concerning that flight. This information must include&#x2014;</P>
    <P>(a) For a flight under IFR or a flight not in the vicinity of an airport, weather reports and forecasts, <I>fuel requirements</I>, alternatives available;</P>
    <P>(b) For any flight, runway lengths at airports of intended use, and the following takeoff and landing distance information:</P>
    <P>(1) For civil aircraft for which an approved Airplane or Rotorcraft Flight Manual containing takeoff and landing distance data is required, the takeoff and landing distance data contained therein; and</P>
    <CITA TYPE="N">[Docket 18334, 54 FR 34292, Aug. 18, 1989]</CITA>
    </DIV8>
    <DIV8 N="91.104" TYPE="SECTION">
    <HEAD>&#xA7; 91.104 [Reserved]</HEAD>
    </DIV8>
    </DIV7>
    <DIV8 N="91.155" TYPE="SECTION">
    <HEAD>&#xA7; 91.155 Basic VFR weather minimums.</HEAD>
    <P>(a) Except as provided in paragraph (b) of this section, no person may operate an aircraft under VFR when the flight visibility is less, or at a distance from clouds that is less, than that prescribed for the corresponding altitude and class of airspace in the following table:</P>
    <DIV><TABLE><TR><TH>Airspace</TH><TH>Flight visibility</TH></TR><TR><TD>Class B</TD><TD>3 statute miles</TD></TR></TABLE></DIV>
    </DIV8>
    </DIV6>
    <DIV9 N="Appendix A to Part 91" TYPE="APPENDIX">
    <HEAD>Appendix A to Part 91&#x2014;Category II Operations: Manual, Instruments, Equipment, and Maintenance</HEAD>
    <P>1. General.</P>
    </DIV9>
    </DIV5>
    """

    // MARK: CFRParser

    func testParsesHeadingSubpartsAndSections() throws {
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        XCTAssertEqual(r.heading, "PART 91—GENERAL OPERATING AND FLIGHT RULES")
        XCTAssertEqual(r.subparts, [.init(letter: "B", title: "Subpart B—Flight Rules")])
        XCTAssertEqual(r.sections.map(\.number),
                       ["Special Federal Aviation Regulation No. 60", "91.103", "91.155", "Appendix A to Part 91"],
                       "reserved sections are dropped; SFARs and appendices are kept by name")
    }

    func testSectionTitleTextAndSubpart() throws {
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        let s = try XCTUnwrap(r.sections.first { $0.number == "91.103" })
        XCTAssertEqual(s.title, "Preflight action.")
        XCTAssertEqual(s.subpart, "B")
        XCTAssertEqual(s.label, "§ 91.103")
        XCTAssertEqual(s.paragraphs.count, 4, "CITA (amendment history) is not a paragraph")
        XCTAssertTrue(s.paragraphs[1].contains("weather reports and forecasts, fuel requirements, alternatives"),
                      "inline <I> text stays in its paragraph: \(s.paragraphs[1])")
        XCTAssertFalse(s.paragraphs.joined().contains("Docket"))
    }

    func testTablesFlattenToRows() throws {
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        let s = try XCTUnwrap(r.sections.first { $0.number == "91.155" })
        XCTAssertEqual(Array(s.paragraphs.suffix(2)), ["Airspace\tFlight visibility", "Class B\t3 statute miles"])
        XCTAssertTrue(CFRSection.isTableRow(s.paragraphs.last!))
        XCTAssertFalse(CFRSection.isTableRow(s.paragraphs[0]))
        XCTAssertEqual(CFRSection.plain("\t\t1,000 feet above."), "1,000 feet above.")
    }

    func testAppendicesSitOutsideSubparts() throws {
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        let a = try XCTUnwrap(r.sections.first { $0.number == "Appendix A to Part 91" })
        XCTAssertTrue(a.isAppendix)
        XCTAssertNil(a.subpart)
        XCTAssertEqual(a.title, "Category II Operations: Manual, Instruments, Equipment, and Maintenance")
        let sfar = try XCTUnwrap(r.sections.first)
        XCTAssertTrue(sfar.isAppendix)
        XCTAssertEqual(sfar.title, "Air Traffic Control System Emergency Operation")
    }

    func testMalformedXMLIsNil() {
        XCTAssertNil(CFRParser.parse(Data("<DIV5><HEAD>broken".utf8)))
    }

    func testSearchMatchesNumberTitleAndBody() throws {
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        let s = try XCTUnwrap(r.sections.first { $0.number == "91.103" })
        XCTAssertTrue(s.matches("91.103"))
        XCTAssertTrue(s.matches("preflight"))
        XCTAssertFalse(s.matches("runway"))
        XCTAssertNotNil(s.bodyMatch("RUNWAY LENGTHS"))
    }

    // MARK: Indentation

    func testIndentLevels() {
        let paras = ["Intro text.", "(a) General.", "(1) A number.", "(i) Roman.", "(ii) Roman.",
                     "(A) Capital.", "(2) Number.", "(b) Letter.", "(h) Letter.", "(i) Next letter after h."]
        XCTAssertEqual(CFRIndent.levels(paras), [0, 1, 2, 3, 3, 4, 2, 1, 1, 1])
    }

    func testRomanAfterNumberEvenFollowingH() {
        XCTAssertEqual(CFRIndent.levels(["(h) Letter.", "(1) Number.", "(i) Roman under (1)."]), [1, 2, 3])
    }

    // MARK: AIM discovery

    private let publicationsHTML = """
    <li><a href="atpubs/aim_html/index.html">AIM (HTML)</a></li>
    <li><a href="media/AIM_Chg_3_dtd_7-9-26.pdf">Change 3</a></li>
    <li><a href="media/aim_basic_w_chg1_chg2_and_chg3_dtd_7_9_26_notice_to_airmen.pdf">AIM Basic w/ Change 1, 2 and 3</a></li>
    <li><a href="media/AIM_Chg2_dtd_1-22-26.pdf">Change 2</a></li>
    """

    func testDiscoversConsolidatedAIMNotChangePages() {
        let url = AIMSource.discover(inHTML: publicationsHTML)
        XCTAssertEqual(url?.absoluteString,
                       "https://www.faa.gov/air_traffic/publications/media/aim_basic_w_chg1_chg2_and_chg3_dtd_7_9_26_notice_to_airmen.pdf")
    }

    func testNoAIMLinkIsNil() {
        XCTAssertNil(AIMSource.discover(inHTML: #"<a href="media/AIM_Chg_3_dtd_7-9-26.pdf">Change 3</a>"#))
    }

    // MARK: Currency

    private func stored(_ url: String, lm: String? = "Tue, 10 Nov 2026 17:00:59 GMT") -> AIMEdition {
        AIMEdition(sourceURL: url, edition: "AIM", lastModified: lm, bytes: 1, downloaded: Date())
    }

    func testAIMNewerWhenFileNameChanges() {
        let old = stored("https://www.faa.gov/air_traffic/publications/media/aim_basic_w_chg1_and_chg2.pdf")
        let new = URL(string: "https://www.faa.gov/air_traffic/publications/media/aim_basic_w_chg1_chg2_and_chg3.pdf")!
        XCTAssertTrue(AIMSource.isNewer(remoteURL: new, remoteLastModified: nil, than: old))
    }

    func testAIMNewerWhenReissuedUnderSameName() {
        let u = "https://www.faa.gov/a/aim_basic.pdf"
        XCTAssertTrue(AIMSource.isNewer(remoteURL: URL(string: u)!, remoteLastModified: "Wed, 11 Nov 2026 09:00:00 GMT", than: stored(u)))
    }

    func testAIMCurrentWhenUnchangedOrUnknown() {
        let u = "https://www.faa.gov/a/aim_basic.pdf"
        XCTAssertFalse(AIMSource.isNewer(remoteURL: URL(string: u)!, remoteLastModified: "Tue, 10 Nov 2026 17:00:59 GMT", than: stored(u)))
        XCTAssertFalse(AIMSource.isNewer(remoteURL: URL(string: u)!, remoteLastModified: nil, than: stored(u)),
                       "a HEAD that returns no date is not evidence of a new edition")
    }

    // MARK: Catalog and storage

    func testCatalogIdsUniqueAndRecommendedSet() {
        let ids = RegulationPart.catalog.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(RegulationPart.catalog.filter(\.recommended).map(\.shortLabel),
                       ["Part 1", "Part 61", "Part 91", "Part 141", "NTSB 830"])
        let p91 = RegulationPart.catalog.first { $0.part == "91" }!
        XCTAssertEqual(p91.webURL(section: "91.103").absoluteString, "https://www.ecfr.gov/current/title-14/section-91.103")
    }

    @MainActor
    func testLibraryReloadsWhatWasStored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = FARAIMLibrary(directory: dir)
        XCTAssertFalse(lib.hasAnything)

        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        let p91 = RegulationPart.catalog.first { $0.part == "91" }!
        let doc = CFRDocument(part: p91, heading: r.heading, subparts: r.subparts, sections: r.sections,
                              asOf: "2026-11-12", amendedOn: "2026-11-10", downloaded: Date())
        try JSONEncoder().encode(doc).write(to: dir.appendingPathComponent("cfr-\(p91.id).json"))

        let reopened = FARAIMLibrary(directory: dir)
        XCTAssertEqual(reopened.downloadedParts.map(\.part), [p91])
        XCTAssertNil(reopened.aim, "aim.json without the PDF is not a downloaded AIM")
        reopened.delete(p91)
        XCTAssertFalse(FARAIMLibrary(directory: dir).hasAnything)
    }
}
