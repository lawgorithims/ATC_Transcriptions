import PDFKit
import XCTest
@testable import ATCTranscribe

/// A chart on the map is one procedure: its name, its placement and its page. And the plate viewer opens
/// a page fitted to the width of the screen.
@MainActor
final class Fix121PlateTests: XCTestCase {

    private var written: [URL] = []
    override func tearDown() {
        for u in written { try? FileManager.default.removeItem(at: u) }
        written = []
        super.tearDown()
    }

    private func page(_ text: String) -> Data {
        let box = CGRect(x: 0, y: 0, width: 387, height: 594)          // an FAA plate
        return UIGraphicsPDFRenderer(bounds: box).pdfData { ctx in
            ctx.beginPage()
            (text as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: [.font: UIFont.systemFont(ofSize: 12)])
        }
    }

    /// The page of `proc` where the plate store keeps it; removed afterwards unless it was there before.
    private func stored(_ proc: AirportProcedure) throws -> URL {
        let url = try XCTUnwrap(PlateStore.localURL(proc))
        if !FileManager.default.fileExists(atPath: url.path) {
            PlateStore.prepare(url.deletingLastPathComponent())
            try page(proc.name).write(to: url)
            written.append(url)
        }
        return url
    }

    private func charts() throws -> (approach: AirportProcedure, diagram: AirportProcedure) {
        let all = Procedures.forAirport("KBOS")
        let approach = try XCTUnwrap(all.first { $0.category == .approach && PlateGeoref.lookup(pdf: $0.pdf) != nil })
        let diagram = try XCTUnwrap(all.first { $0.code == "APD" && PlateGeoref.lookup(pdf: $0.pdf) != nil })
        return (approach, diagram)
    }

    func testEachChartIsPlacedAtItsOwnPosition() throws {
        let (approach, diagram) = try charts()
        let m = AppModel()
        for proc in [approach, diagram, approach] {
            XCTAssertTrue(m.overlayPlate(proc, airport: "KBOS", pdf: try stored(proc)))
            let g = try XCTUnwrap(PlateGeoref.lookup(pdf: proc.pdf))
            XCTAssertEqual(m.plateOverlay?.name, proc.name)
            XCTAssertEqual(m.plateOverlay?.pdf, proc.pdf)
            XCTAssertEqual(m.plateOverlay?.centerLat, g.centerLat)
            XCTAssertEqual(m.plateOverlay?.widthMeters, g.widthMeters)
        }
    }

    /// What the flip did: the diagram's page with the approach's name and position.
    func testOneChartsPageAtAnotherChartsPositionIsRefused() throws {
        let (approach, diagram) = try charts()
        let m = AppModel()
        XCTAssertFalse(m.overlayPlate(approach, airport: "KBOS", pdf: try stored(diagram)))
        XCTAssertNil(m.plateOverlay)
        XCTAssertNotNil(m.transientMessage, "and the pilot is told")
        XCTAssertFalse(m.overlayPlate(diagram, airport: "KBOS", pdf: try stored(approach)))
        XCTAssertNil(m.plateOverlay)
    }

    func testAMissingPositionIsExplainedOnlyWhereOneIsExpected() {
        func p(_ code: String, _ name: String) -> AirportProcedure { AirportProcedure(code: code, name: name, pdf: "X.PDF") }
        XCTAssertTrue(PlateViewer.expectsMapPosition(p("APD", "AIRPORT DIAGRAM")))
        XCTAssertTrue(PlateViewer.expectsMapPosition(p("IAP", "ILS RWY 4")))
        XCTAssertFalse(PlateViewer.expectsMapPosition(p("DP", "LUCIT THREE")))
        XCTAssertFalse(PlateViewer.expectsMapPosition(p("MIN", "ALTERNATE MINIMUMS")))
    }

    // MARK: fit to width

    private func hosted(width: CGFloat) -> PDFView {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 1000))
        let v = PDFView(frame: window.bounds)
        v.displayMode = .singlePageContinuous
        window.addSubview(v)
        window.isHidden = false
        addTeardownBlock { @MainActor in window.isHidden = true }
        return v
    }

    func testAPlateOpensAtTheWidthOfTheView() throws {
        let v = hosted(width: 1000)
        let state = PDFKitView.State()
        state.watchZoom(v)
        PDFKitView.show(PDFDocument(data: page("A")), in: v)
        v.layoutIfNeeded()
        XCTAssertTrue(v.autoScales, "setting a limit turns it off, so it must be set last")
        XCTAssertEqual(v.scaleFactor, v.scaleFactorForSizeToFit, accuracy: 0.01)
        XCTAssertGreaterThan(v.scaleFactor, 2, "a 387 pt page in a 1000 pt view")
        v.scaleFactor = 3                                             // a pinch
        v.scaleFactor = 8
        XCTAssertEqual(v.scaleFactor, 8, accuracy: 0.01, "and the pilot can still zoom right in")
    }

    func testTheNextPlateDoesNotKeepTheLastOnesZoom() throws {
        let v = hosted(width: 1000)
        PDFKitView.show(PDFDocument(data: page("A")), in: v)
        v.layoutIfNeeded()
        v.scaleFactor = 6                                             // what a pinch leaves behind
        PDFKitView.show(PDFDocument(data: page("B")), in: v)
        v.layoutIfNeeded()
        XCTAssertTrue(v.autoScales)
        XCTAssertEqual(v.scaleFactor, v.scaleFactorForSizeToFit, accuracy: 0.01)
    }
}
