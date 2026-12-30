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

    /// One stuck or refused page must not end the download, and a real error must not be tried again.
    func testAStuckOrRefusedRequestIsTriedAgain() async throws {
        let url = URL(string: "https://www.faa.gov")!
        func answer(_ code: Int) -> URLResponse { HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)! }
        var tries = 0
        let (n, _) = try await FARAIMLibrary.retrying(waits: [0, 0, 0]) { () -> (Int, URLResponse) in
            tries += 1
            if tries == 1 { throw URLError(.timedOut) }
            return (tries, answer(tries == 2 ? 403 : 200))
        }
        XCTAssertEqual(n, 3)
        tries = 0
        do {
            _ = try await FARAIMLibrary.retrying(waits: [0, 0]) { () -> (Int, URLResponse) in tries += 1; throw URLError(.notConnectedToInternet) }
            XCTFail("no connection is an error")
        } catch { XCTAssertEqual(tries, 1) }
        tries = 0
        let (_, last) = try await FARAIMLibrary.retrying(waits: [0, 0]) { () -> (Int, URLResponse) in tries += 1; return (0, answer(403)) }
        XCTAssertEqual(tries, 3)
        XCTAssertEqual((last as? HTTPURLResponse)?.statusCode, 403, "the refusal is reported once the tries run out")
    }

    /// A refused burst or a server fault is worth another try; a missing page is not.
    func testOnlyRefusalsAndServerFaultsAreRetried() {
        func r(_ code: Int) -> URLResponse {
            HTTPURLResponse(url: URL(string: "https://www.faa.gov")!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
        for code in [403, 429, 500, 503] { XCTAssertTrue(FARAIMLibrary.worthRetrying(r(code)), "\(code)") }
        for code in [200, 304, 404] { XCTAssertFalse(FARAIMLibrary.worthRetrying(r(code)), "\(code)") }
    }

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
        XCTAssertEqual(CFRIndent.levels(["(h) Letter.", "(1) Number.", "(i) Roman under (1).", "(ii) Roman."]), [1, 2, 3, 3])
    }

    /// 14 CFR 61.31: the tailwheel rule is (i), after an (h) with numbered items.
    func testLetterIAfterNumberedH() {
        XCTAssertEqual(CFRIndent.levels(["(h) Type training.", "(1) One.", "(2) Two.", "(i) Tailwheel.", "(1) No person may.",
                                         "(i) Takeoffs;", "(ii) Landings.", "(2) Exception.", "(j) Next."]),
                       [1, 2, 2, 1, 2, 3, 3, 2, 1])
        XCTAssertEqual(CFRIndent.levels(["(h) Letter.", "(1) Number.", "(i) The last paragraph."]), [1, 2, 1])
        XCTAssertEqual(CFRIndent.levels(["(h) Letter.", "(2) Number.", "(i)(1) Letter and number."]), [1, 2, 1])
        XCTAssertEqual(CFRIndent.levels(["(h) Letter.", "(1) Number.", "(i) Roman.", "(A) Capital.", "(1) Deeper.", "(ii) Roman."]),
                       [1, 2, 3, 4, 2, 3])
    }

    func testLettersVAndXAfterNumberedParagraphs() {
        XCTAssertEqual(CFRIndent.levels(["(u) Letter.", "(1) Number.", "(v) Next letter.", "(w) Letter.", "(1) Number.", "(x) Next letter."]),
                       [1, 2, 1, 1, 2, 1])
        XCTAssertEqual(CFRIndent.levels(["(u) Letter.", "(1) Number.", "(i) R.", "(ii) R.", "(iii) R.", "(iv) R.", "(v) R.", "(2) Number."]),
                       [1, 2, 3, 3, 3, 3, 3, 2])
    }

    // MARK: Fractions and line breaks

    func testFractionsSuperscriptsAndLineBreaksInTables() throws {
        let xml = """
        <DIV5 N="91" TYPE="PART"><HEAD>PART 91</HEAD><DIV8 N="91.175" TYPE="SECTION"><HEAD>§ 91.175 Takeoff and landing under IFR.</HEAD>
        <DIV><TABLE><TR><TD>6,000</TD><TD>1<sup>1</sup>&#x2044;<sub>4</sub></TD></TR>
        <TR><TD>1,600</TD><TD><sup>1</sup>&#x2044;<sub>4</sub></TD></TR>
        <TR><TD>Class C</TD><TD>500 feet below.<br/>1,000 feet above.<br/>2,000 feet horizontal.</TD></TR></TABLE></DIV>
        </DIV8></DIV5>
        """
        let s = try XCTUnwrap(CFRParser.parse(Data(xml.utf8))?.sections.first)
        XCTAssertEqual(s.paragraphs, ["6,000\t1 1⁄4", "1,600\t1⁄4", "Class C\t500 feet below. 1,000 feet above. 2,000 feet horizontal."],
                       "one and a quarter must not read as eleven quarters")
        let html = try XCTUnwrap(s.html)
        XCTAssertTrue(html.contains("<td>1<sup>1</sup>⁄<sub>4</sub></td>"), html)
        XCTAssertTrue(html.contains("500 feet below.<br>1,000 feet above.<br>2,000 feet"), html)
    }

    // MARK: Library search

    func testSearchDropsCitationPrefixesAndFallsBackToEveryWord() throws {
        for typed in ["14 CFR 91.155", "FAR 91.155", "§ 91.155", "14 CFR § 91.155", "91.155(b)", "91.155"] {
            XCTAssertEqual(LibraryQuery(typed).text, "91.155", typed)
        }
        XCTAssertEqual(LibraryQuery("AIM 6−4−2").text, "6-4-2")
        XCTAssertEqual(LibraryQuery("far from clouds").text, "far from clouds", "a word, not a prefix")
        XCTAssertEqual(LibraryQuery("section 91.155").text, "91.155")
        XCTAssertEqual(LibraryQuery("Section 4").text, "Section 4", "a heading, not a citation")

        let secs = try XCTUnwrap(CFRParser.parse(Data(part91.utf8))).sections
        XCTAssertEqual(CFRSearch.search(LibraryQuery("FAR 91.155"), in: secs).first.map { secs[$0.index].number }, "91.155")
        let words = CFRSearch.search(LibraryQuery("runway weather"), in: secs)
        XCTAssertEqual(words.map { secs[$0.index].number }, ["91.103"], "both words are in the section, not side by side")
        XCTAssertNotNil(words.first?.snippet)
        XCTAssertTrue(CFRSearch.search(LibraryQuery("runway parachute"), in: secs).isEmpty)
        XCTAssertTrue(CFRSearch.search(LibraryQuery("5-4-9"), in: secs).isEmpty, "a paragraph number is not three words")
    }

    func testPartFilterMarksThePublishedText() throws {
        let secs = try XCTUnwrap(CFRParser.parse(Data(part91.utf8))).sections
        let vfr = try XCTUnwrap(secs.first { $0.number == "91.155" })
        XCTAssertEqual(CFRSearch.mark(LibraryQuery("FAR 91.155(b)"), in: vfr), "91.155")
        XCTAssertEqual(CFRSearch.mark(LibraryQuery("basic vfr"), in: vfr), "Basic VFR")
        XCTAssertNil(CFRSearch.mark(LibraryQuery(" "), in: vfr))
        let dashed = CFRSection(number: "91.1", title: "x", subpart: nil, paragraphs: ["Use two\u{2010}way radio."])
        XCTAssertEqual(CFRSearch.mark(LibraryQuery("two-way"), in: dashed), "two\u{2010}way")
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

    // MARK: Checks and partial updates

    /// A library holding the AIM (PDF and text) and Part 91, as left on disk. The PDF is a placeholder.
    @MainActor
    private func library(textAge: TimeInterval = -60, aimParser: Int? = AIMHTML.parserVersion,
                         farParser: Int? = CFRParser.version, page: String? = nil) throws -> FARAIMLibrary {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let html = dir.appendingPathComponent("aim_html")
        try FileManager.default.createDirectory(at: html, withIntermediateDirectories: true)
        let now = Date(), enc = JSONEncoder()
        try Data("pdf".utf8).write(to: dir.appendingPathComponent("aim.pdf"))
        try enc.encode(AIMEdition(sourceURL: "https://www.faa.gov/a/aim_basic.pdf", edition: "AIM", lastModified: nil, bytes: 3, downloaded: now))
            .write(to: dir.appendingPathComponent("aim.json"))
        var text = AIMTextIndex(edition: "Basic", pages: [AIMTextPage(file: "chap5_section_4.html", chapter: nil, title: "Section 4", paragraphs: [])],
                                downloaded: now.addingTimeInterval(-textAge), missingFigures: 0)
        text.parser = aimParser
        try enc.encode(text).write(to: html.appendingPathComponent("index.json"))
        try page?.write(to: html.appendingPathComponent("chap5_section_4.html"), atomically: true, encoding: .utf8)
        let r = try XCTUnwrap(CFRParser.parse(Data(part91.utf8)))
        var doc = CFRDocument(part: RegulationPart.catalog.first { $0.part == "91" }!, heading: r.heading, subparts: r.subparts,
                              sections: r.sections, asOf: "2026-11-12", amendedOn: "2026-11-10", downloaded: now)
        doc.parser = farParser
        try enc.encode(doc).write(to: dir.appendingPathComponent("cfr-14-91.json"))
        return FARAIMLibrary(directory: dir)
    }

    @MainActor
    func testAFailedCheckNeverSaysCurrentAndKeepsBadges() throws {
        let lib = try library()
        XCTAssertEqual(lib.updates, [])
        lib.applyCheck(["aim": true, "14-91": false])
        XCTAssertEqual(lib.updates, ["aim"])
        let checked = try XCTUnwrap(lib.lastChecked)

        lib.applyCheck([:])
        XCTAssertEqual(lib.updates, ["aim"], "no answer does not clear what an earlier check found")
        XCTAssertEqual(lib.lastChecked, checked)
        XCTAssertTrue(lib.message?.hasPrefix("Could not check") ?? false, lib.message ?? "nil")

        lib.applyCheck(["aim": false])
        XCTAssertEqual(lib.message, "Could not check Part 91 for updates. Try again later.")

        lib.applyCheck(["aim": false, "14-91": false])
        XCTAssertEqual(lib.updates, [])
        XCTAssertEqual(lib.message, "Everything downloaded is current.")
    }

    @MainActor
    func testCheckIgnoresAnswersAboutCopiesDeletedOrReplacedMeanwhile() throws {
        let lib = try library()
        lib.applyCheck(["aim": true, "14-91": true], started: .distantPast)
        XCTAssertEqual(lib.updates, [], "both were downloaded after the check began")
        XCTAssertFalse(lib.aimPDFSuperseded)

        lib.deleteAIM()
        lib.applyCheck(["aim": true, "14-91": false])
        XCTAssertFalse(lib.aimPDFSuperseded)
        XCTAssertEqual(lib.updates, [], "a deleted AIM is not offered as an update")
    }

    @MainActor
    func testUnreadablePublicationsPageLeavesTheStoredAIM() async throws {
        let lib = try library()
        let before = lib.aim
        await lib.downloadAIM(from: nil)
        XCTAssertEqual(lib.aim, before)
        XCTAssertTrue(lib.message?.contains("unchanged") ?? false, lib.message ?? "nil")
    }

    @MainActor
    func testTextOlderThanThePDFKeepsTheUpdateBadge() throws {
        let lib = try library(textAge: 3600)
        XCTAssertTrue(lib.aimTextBehind)
        XCTAssertFalse(lib.aimPDFSuperseded, "only the text needs downloading")
        XCTAssertEqual(lib.updates, ["aim"], "known at launch, without a check")
        lib.applyCheck(["aim": false, "14-91": false])
        XCTAssertEqual(lib.updates, ["aim"])
        XCTAssertNil(lib.message, "not current")
    }

    // MARK: Copies stored by an older parser

    @MainActor
    func testPartFromAnOlderParserNeedsAnUpdate() throws {
        let lib = try library(farParser: nil)
        XCTAssertTrue(try XCTUnwrap(lib.parts["14-91"]).isStale)
        XCTAssertEqual(lib.updates, ["14-91"])
        lib.applyCheck(["aim": false, "14-91": false])
        XCTAssertEqual(lib.updates, ["14-91"], "an unchanged regulation still has to be read again")

        XCTAssertTrue(lib.isStale(.far(part: "14-91", section: "91.155")), "Ask warns about its passages")
        XCTAssertFalse(lib.isStale(.aim(paragraph: "6-4-2")))
        let doc = try XCTUnwrap(lib.parts["14-91"]), section = try XCTUnwrap(doc.sections.first)
        XCTAssertTrue(doc.sharedText(section).contains(CFRDocument.staleNote))
        let current = try XCTUnwrap(try library().parts["14-91"])
        XCTAssertFalse(current.sharedText(section).contains(CFRDocument.staleNote))
    }

    @MainActor
    func testAIMTextFromAnOlderParserIsReadAgainFromItsPages() async throws {
        let body = #"<h4 class="paragraph-title" data-rev="basic" id="5-4-9">5-4-9. Procedure Turn</h4><p>Reverse course.</p>"#
        let lib = try library(aimParser: nil, page: AIMHTML.storedPage(body: body, previous: nil, next: nil))
        await lib.aimTextReady()
        XCTAssertEqual(lib.aimText?.paragraph("5-4-9")?.text, "Reverse course.")
        XCTAssertEqual(lib.updates, [])
        let again = FARAIMLibrary(directory: lib.dir)
        XCTAssertEqual(again.aimText?.isStale, false, "stored, so it is read again only once")
        XCTAssertNotNil(again.aimText?.paragraph("5-4-9"))
    }

    @MainActor
    func testAIMTextThatCannotBeReadAgainNeedsAnUpdate() async throws {
        let lib = try library(aimParser: nil, page: nil)
        await lib.aimTextReady()
        XCTAssertTrue(lib.aimTextBehind)
        XCTAssertEqual(lib.updates, ["aim"])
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
