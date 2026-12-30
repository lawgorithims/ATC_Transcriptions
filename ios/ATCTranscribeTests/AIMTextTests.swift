import XCTest
@testable import ATCTranscribe

/// The AIM's text edition (FAA HTML), the paragraph ↔ PDF page map that lets the reader switch
/// views without losing its place, and the FAR section HTML that carries tables and figures.
///
/// The HTML is trimmed from faa.gov/air_traffic/publications/atpubs/aim_html (Change 3, 2026-07-09).
final class AIMTextTests: XCTestCase {

    private let indexHTML = """
    <a class="nav-link" href="./appendix_1.html">Appendix 1</a>
    <a href="./chap_0.html">Chapter 0</a>
    <a class="nav-link" href="./chap0_section_0.html">Explanation of Changes</a>
    <a href="./chap10_section_1.html">Section 1</a>
    <a href="./chap6_section_4.html">Section 4</a>
    <a href="./chap1_section_2.html">Section 2</a>
    <a href="./chap1_section_1.html">Section 1</a>
    <a href="./chap6_section_4.html">Section 4 again</a>
    <p><strong>Effective:</strong> 7/9/2026</p>
    <p><strong>Change:</strong> Change 3</p>
    """

    private let sectionHTML = """
    <html><head><title>AIM</title></head><body><header>nav</header><div class="main-wrapper">
    <main role="main"><article class="nested0" id="chap6_section_4">
    <h1 class="chapter-title text-center">Chapter 6. Emergency Procedures</h1>
    <h2 class="section-title text-center">Section 4. Two&#8208;way Radio Communications Failure</h2>
    <div class="body conbody">
    <h4 class="paragraph-title" id="6-4-1">6-4-1. Two&#8208;way Radio Communications Failure</h4>
    <ol class="ol level-one"><li class="li">It is virtually impossible to provide regulations &amp; procedures.</li></ol>
    <script>alert(1)</script>
    <h4 class="paragraph-title" id="6-4-2">6-4-2. Transponder Operation During Two&#8208;way Communications Failure</h4>
    <ol class="ol level-one"><li class="li">If an aircraft with a coded radar beacon transponder experiences a loss of two&#8208;way radio capability, the pilot should adjust the transponder to reply on Mode A/3, Code 7600.</li></ol>
    <figure class="fig"><figcaption><span class="fig-number">FIG 6-4-1</span></figcaption><img class="image" src="./images/aim0604_Auto1.png" alt="x"></figure>
    <div class="table-scroll-box"><table><caption><span class="tbl-number">TBL 6-4-1</span></caption><tr><td><img src="./images/aim0604_Auto2.svg"></td></tr></table></div>
    </div></article></main></div><footer>Previous | Next</footer></body></html>
    """

    // MARK: AIMHTML

    func testPageFilesInReadingOrderWithoutDuplicates() {
        XCTAssertEqual(AIMHTML.pageFiles(inIndex: indexHTML),
                       ["chap0_section_0.html", "chap1_section_1.html", "chap1_section_2.html",
                        "chap6_section_4.html", "chap10_section_1.html", "appendix_1.html"],
                       "chapter pages and the sidebar's appendix-first order are not reading order")
    }

    func testEdition() {
        XCTAssertEqual(AIMHTML.edition(inIndex: indexHTML), "Change 3 · effective 7/9/2026")
        XCTAssertEqual(AIMHTML.edition(inIndex: "<p>nothing</p>"), "Current edition")
    }

    func testMainContentDropsChromeAndScripts() throws {
        let body = try XCTUnwrap(AIMHTML.mainContent(sectionHTML))
        XCTAssertTrue(body.contains(#"id="6-4-2""#))
        XCTAssertFalse(body.contains("<script"))
        XCTAssertFalse(body.contains("<header"))
        XCTAssertFalse(body.contains("Previous | Next"))
    }

    func testParagraphsTitlesAndText() throws {
        let body = try XCTUnwrap(AIMHTML.mainContent(sectionHTML))
        let page = AIMHTML.page(file: "chap6_section_4.html", body: body)
        XCTAssertEqual(page.chapter, "Chapter 6. Emergency Procedures")
        XCTAssertEqual(page.title, "Section 4. Two‐way Radio Communications Failure")
        XCTAssertEqual(page.paragraphs.map(\.id), ["6-4-1", "6-4-2"])
        XCTAssertEqual(page.paragraphs[1].title, "Transponder Operation During Two‐way Communications Failure")
        XCTAssertEqual(page.paragraphs[0].text, "It is virtually impossible to provide regulations & procedures.")
        XCTAssertTrue(page.paragraphs[1].text.contains("Code 7600"))
        XCTAssertEqual(page.paragraphs[1].file, "chap6_section_4.html")
    }

    /// The 24 Dec 2026 edition marks revised paragraphs with `data-rev` between class and id.
    func testRevisedParagraphsAreParagraphs() {
        let body = """
        <h4 class="paragraph-title" id="5-4-8">5-4-8. Special Instrument Approach Procedures</h4><p>Special.</p>
        <h4 class="paragraph-title" data-rev="basic" id="5-4-9">5-4-9. Procedure Turn</h4><p>Reverse course.</p>
        <h4 data-rev="basic" id="5-4-10" class="paragraph-title">5-4-10. Timed Approaches</h4><p>Timed.</p>
        """
        let p = AIMHTML.page(file: "chap5_section_4.html", body: body).paragraphs
        XCTAssertEqual(p.map(\.id), ["5-4-8", "5-4-9", "5-4-10"])
        XCTAssertEqual(p.map(\.text), ["Special.", "Reverse course.", "Timed."])
        XCTAssertEqual(AIMHTML.storedBody(AIMHTML.storedPage(body: body, previous: nil, next: nil))
            .map { AIMHTML.page(file: "chap5_section_4.html", body: $0).paragraphs }, p, "a stored page reads the same again")
    }

    func testImagesIncludeFiguresAndTableArt() throws {
        let body = try XCTUnwrap(AIMHTML.mainContent(sectionHTML))
        XCTAssertEqual(AIMHTML.images(in: body), ["images/aim0604_Auto1.png", "images/aim0604_Auto2.svg"])
    }

    func testStoredPageLinksNeighbours() {
        let prev = AIMTextPage(file: "chap6_section_3.html", chapter: nil, title: "Section 3. Distress", paragraphs: [])
        let html = AIMHTML.storedPage(body: "<p>x</p>", previous: prev, next: nil)
        XCTAssertTrue(html.contains(#"href="chap6_section_3.html""#))
        XCTAssertTrue(html.contains("‹ Section 3. Distress"))
        XCTAssertTrue(html.contains(#"name="viewport""#))
    }

    func testEntityDecoding() {
        XCTAssertEqual(AIMHTML.decodeEntities("A &amp; B &#8208; &#x2014; &lt;x&gt; &amp;lt;"), "A & B ‐ — <x> &lt;")
        XCTAssertEqual(AIMHTML.plain("<b>Two</b>\n  <i>way</i>"), "Two way")
    }

    // MARK: Page map

    private let map = AIMPageMap(spots: [
        .init(id: "6-4-1", page: 511, y: 700),
        .init(id: "6-4-2", page: 512, y: 300),
        .init(id: "6-4-3", page: 512, y: 200),
        .init(id: "6-5-1", page: 514, y: 720),
    ])

    func testParagraphAtPDFPosition() {
        XCTAssertEqual(map.paragraph(atPage: 512, top: 700), "6-4-1", "top of 512: still reading 6-4-1 from the page before")
        XCTAssertEqual(map.paragraph(atPage: 512, top: 310), "6-4-2", "a heading just below the top edge counts")
        XCTAssertEqual(map.paragraph(atPage: 512, top: 150), "6-4-3")
        XCTAssertEqual(map.paragraph(atPage: 513, top: 800), "6-4-3")
        XCTAssertEqual(map.paragraph(atPage: 10, top: 800), "6-4-1", "before the first heading: the first paragraph")
    }

    func testSpotForParagraph() {
        XCTAssertEqual(map.spot("6-4-2")?.page, 512)
        XCTAssertNil(map.spot("9-9-9"))
    }

    func testMapRoundTripsEveryParagraph() {
        for s in map.spots {
            XCTAssertEqual(map.paragraph(atPage: s.page, top: s.y), s.id, "text → PDF → text must land where it started")
        }
    }

    // MARK: Search

    private var index: AIMTextIndex {
        let body = AIMHTML.mainContent(sectionHTML)!
        return AIMTextIndex(edition: "Change 3", pages: [AIMHTML.page(file: "chap6_section_4.html", body: body)],
                            downloaded: Date(), missingFigures: 0)
    }

    func testSearchByNumberTitleAndText() {
        XCTAssertEqual(AIMTextSearch.search("6-4-2", in: index).map(\.id), ["6-4-2"])
        XCTAssertEqual(AIMTextSearch.search("6−4−2", in: index).map(\.id), ["6-4-2"], "the PDF's minus sign works too")
        XCTAssertEqual(AIMTextSearch.search("6-4", in: index).map(\.id), ["6-4-1", "6-4-2"])
        let hits = AIMTextSearch.search("7600", in: index)
        XCTAssertEqual(hits.map(\.id), ["6-4-2"])
        XCTAssertNotNil(hits.first?.snippet)
        XCTAssertTrue(AIMTextSearch.search("transponder", in: index).first?.snippet == nil, "a title match is a heading hit")
    }

    func testSearchIgnoresPrefixesAndHyphenKindAndFindsEveryWord() {
        XCTAssertEqual(AIMTextSearch.search("two-way radio communications failure", in: index).first?.id, "6-4-1", "the FAA writes U+2010")
        XCTAssertEqual(AIMTextSearch.search("AIM 6-4-2", in: index).map(\.id), ["6-4-2"])
        let words = AIMTextSearch.search("transponder 7600", in: index)
        XCTAssertEqual(words.map(\.id), ["6-4-2"])
        XCTAssertEqual(words.first?.mark, "7600")
        XCTAssertTrue(AIMTextSearch.search("transponder parachute", in: index).isEmpty)
    }

    // MARK: Remembered place

    func testPlaceTakesItsFileFromTheParagraph() {
        XCTAssertEqual(AIMReaderView.place(anchor: "6-4-1", file: "chap6_section_3.html", in: index), "chap6_section_4.html#6-4-1",
                       "the page reports its paragraph before the web view reports the page")
        XCTAssertEqual(AIMReaderView.place(anchor: "9-9-9", file: "chap6_section_3.html", in: index), "chap6_section_3.html#9-9-9")
        XCTAssertNil(AIMReaderView.place(anchor: "9-9-9", file: nil, in: index))
    }

    func testPlaceIsSavedWhenReturningFromAnAppendix() {
        let appendix = AIMTextPage(file: "appendix_3.html", chapter: nil, title: "Appendix 3", paragraphs: [])
        let index = AIMTextIndex(edition: "Change 3", pages: self.index.pages + [appendix], downloaded: Date(), missingFigures: 0)
        XCTAssertEqual(AIMReaderView.place(opened: "appendix_3.html", anchor: "6-4-1", in: index), "appendix_3.html")
        XCTAssertEqual(AIMReaderView.place(opened: "chap6_section_4.html", anchor: "6-4-1", in: index), "chap6_section_4.html#6-4-1",
                       "the paragraph did not change, so only the page load reports it")
        XCTAssertNil(AIMReaderView.place(opened: "chap6_section_4.html", anchor: "5-1-1", in: index), "still the last page's paragraph")
    }

    func testListsThatCarryTheirOwnNumberGetNoSecondMarker() {
        XCTAssertTrue(AIMListStyle.css.contains("ol.ol.authored-marker { list-style-type: none !important;"))
    }

    // MARK: FAR section HTML

    func testCFRSectionHTMLKeepsTablesLevelsAndFigures() throws {
        let xml = """
        <DIV5 N="91" TYPE="PART"><HEAD>PART 91</HEAD>
        <DIV8 N="91.121" TYPE="SECTION"><HEAD>§ 91.121 Altimeter settings.</HEAD>
        <P>(a) Each person operating an aircraft shall maintain&#x2014;</P>
        <P>(1) Below 18,000 feet MSL, to&#x2014;</P>
        <P>(i) The current reported <E T="03">altimeter</E> setting;</P>
        <DIV><TABLE border="1"><THEAD><TR><TH colspan="2">Setting</TH></TR></THEAD>
        <TBODY><TR><TD>29.92</TD><TD>180</TD></TR><TR><TD> </TD><TD>185</TD></TR></TBODY></TABLE></DIV>
        <img src="/graphics/er21fe14.021.gif"/>
        <CITA>[Docket 1]</CITA>
        </DIV8></DIV5>
        """
        let r = try XCTUnwrap(CFRParser.parse(Data(xml.utf8)))
        let html = try XCTUnwrap(r.sections.first?.html)
        XCTAssertTrue(html.contains(#"<p class="lvl1">(a) Each person"#), html)
        XCTAssertTrue(html.contains(#"<p class="lvl2">(1) Below"#))
        XCTAssertTrue(html.contains(#"<p class="lvl3">(i) The current reported <i>altimeter</i> setting;</p>"#))
        XCTAssertTrue(html.contains(#"<th colspan="2">Setting</th>"#), "spanning header cells survive")
        XCTAssertTrue(html.contains("<td></td>"), "a continuation row's blank cell is made empty")
        XCTAssertTrue(html.contains(#"<img src="cfr-graphics/er21fe14.021.gif""#))
        XCTAssertFalse(html.contains("Altimeter settings"), "the title is shown by the reader, not repeated")
        XCTAssertFalse(html.contains("Docket"))
        XCTAssertEqual(r.graphics, ["/graphics/er21fe14.021.gif"])
    }

    func testCFRHTMLEscapesText() throws {
        let xml = #"<DIV5 TYPE="PART"><HEAD>P</HEAD><DIV8 N="1.1" TYPE="SECTION"><HEAD>§ 1.1 Defs.</HEAD><P>A &lt;b&gt; &amp; c</P></DIV8></DIV5>"#
        let html = try XCTUnwrap(CFRParser.parse(Data(xml.utf8))?.sections.first?.html)
        XCTAssertTrue(html.contains("A &lt;b&gt; &amp; c"), html)
    }

    func testSectionsStoredWithoutHTMLStillDecode() throws {
        let old = #"{"number":"91.103","title":"Preflight action.","subpart":"B","paragraphs":["x"]}"#
        let s = try JSONDecoder().decode(CFRSection.self, from: Data(old.utf8))
        XCTAssertNil(s.html)
        let doc = #"{"part":{"title":14,"part":"91","name":"x","recommended":true},"heading":"h","subparts":[],"sections":[\#(old)],"asOf":"2026-11-12","amendedOn":"2026-11-10","downloaded":0}"#
        XCTAssertTrue(try JSONDecoder().decode(CFRDocument.self, from: Data(doc.utf8)).isStale, "builds 118 and 119 stored no parser version")
    }
}
