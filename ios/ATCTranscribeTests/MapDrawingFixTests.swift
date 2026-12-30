import XCTest
import MapKit
import SwiftUI
@testable import ATCTranscribe

/// Labels the map's font has, symbols that turn with the chart, overlays in the right place, and a wind slider
/// that fits the window.
final class MapDrawingFixTests: XCTestCase {

    // MARK: letters

    /// The map draws nothing in a tile until every letter in it has arrived, and only these two blocks exist.
    private func drawable(_ s: String) -> Bool { s.unicodeScalars.allSatisfy { $0.value < 512 } }

    func testMapLabelsUseOnlyLettersTheMapHas() throws {
        for ft in [nil, 0, 700, 17_500, 45_000, 99_999] as [Int?] {
            for agl in [false, true] {
                let t = AirspaceLabelAnnotation.altText(ft, agl: agl)
                XCTAssertTrue(drawable(t), t)
                XCTAssertFalse(t.isEmpty, "an unstated altitude is shown, not left out")
            }
        }
        func falling(ceiling: Double?, vis: Double?) -> MetarTrend.Result {
            MetarTrend.Result(ident: "KBOS", current: .vfr, ceilingRateFtPerHr: ceiling, visRateSmPerHr: vis,
                              direction: .deteriorating, projected1h: .vfr, projected2h: .vfr,
                              isSignificant: true, sampleCount: 4)
        }
        let pins = WxTrendPin.pins(from: [falling(ceiling: -400, vis: nil), falling(ceiling: nil, vis: -2)])
        XCTAssertEqual(pins.count, 2)
        for p in pins { XCTAssertTrue(drawable(p.caption), p.caption) }
    }

    /// Every label layer has to name the bundled font. Read from the source: a layer that names none asks for one
    /// that is not there, and the only sign is a map with something missing.
    func testEveryLabelLayerNamesTheBundledFont() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ATCTranscribe/Experimental/MapLibreChartView.swift")
        guard let src = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("source not on this machine") }
        let re = try NSRegularExpression(pattern: #"let (\w+) = MLNSymbolStyleLayer\(identifier: "([^"]+)""#)
        let all = re.matches(in: src, range: NSRange(src.startIndex..., in: src))
        XCTAssertGreaterThan(all.count, 8)
        for (i, m) in all.enumerated() {
            let name = String(src[Range(m.range(at: 1), in: src)!]), id = String(src[Range(m.range(at: 2), in: src)!])
            let from = Range(m.range, in: src)!.upperBound
            let to = i + 1 < all.count ? Range(all[i + 1].range, in: src)!.lowerBound : src.endIndex
            let body = src[from..<to]
            guard body.contains("\(name).text = ") else { continue }           // a symbol with no words
            XCTAssertTrue(body.contains("\(name).textFontNames = NSExpression(forConstantValue: [\"Arial Bold\"])"), id)
        }
    }

    /// A block that is not bundled is answered as empty, so the rest of the tile draws.
    func testAMissingBlockIsAnsweredEmpty() {
        XCTAssertEqual(MBTilesHTTPServer.emptyGlyphRange(forPath: "/font/Arial%20Bold/8448-8703.pbf"), Data())
        XCTAssertEqual(MBTilesHTTPServer.emptyGlyphRange(forPath: "/font/Open%20Sans/0-255.pbf"), Data())
        for bad in ["/font/Arial%20Bold/8448-8702.pbf", "/font/Arial%20Bold/x.pbf", "/font/8448-8703.pbf", "/font/a/-256--1.pbf"] {
            XCTAssertNil(MBTilesHTTPServer.emptyGlyphRange(forPath: bad), bad)
        }
    }

    func testTheServerAnswersAMissingBlock() async throws {
        let s = MBTilesHTTPServer(), up = expectation(description: "listening")
        s.start { _ in up.fulfill() }
        await fulfillment(of: [up], timeout: 10)
        defer { s.stop() }
        func get(_ path: String) async throws -> (Int, Int) {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(s.port)\(path)"))
            let (d, r) = try await URLSession.shared.data(from: url)
            return ((r as? HTTPURLResponse)?.statusCode ?? 0, d.count)
        }
        let arrows = try await get("/font/Arial%20Bold/8448-8703.pbf")
        XCTAssertEqual(arrows.0, 200); XCTAssertEqual(arrows.1, 0)
        let latin = try await get("/font/Arial%20Bold/0-255.pbf")
        XCTAssertEqual(latin.0, 200); XCTAssertGreaterThan(latin.1, 1_000)
    }

    // MARK: turning with the chart

    private func degrees(_ t: CGAffineTransform) -> Double { atan2(t.b, t.a) * 180 / .pi }

    func testAircraftTurnWithTheChart() {
        let turn = ChartMapView.Coordinator.symbolTransform
        XCTAssertEqual(degrees(turn(90, 0)), 0, accuracy: 0.01, "the artwork points east")
        XCTAssertEqual(degrees(turn(90, 90)), -90, accuracy: 0.01, "east is up on a chart turned to 090")
        XCTAssertEqual(degrees(turn(360, 270)), 0, accuracy: 0.01)
        XCTAssertEqual(turn(-1, 90), .identity, "no course: the dot points nowhere")
    }

    // MARK: over the map

    func testAMapPointIsMovedIntoTheSpaceItIsDrawnIn() {
        let p = MapOverlaySpace.point(CGPoint(x: 200, y: 300), safeArea: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0))
        XCTAssertEqual(p, CGPoint(x: 200, y: 241))
        let side = MapOverlaySpace.point(CGPoint(x: 200, y: 300), safeArea: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))
        XCTAssertEqual(side, CGPoint(x: 138, y: 300))
    }

    // MARK: the wind slider

    private func height(_ f: (track: CGFloat, chipBeside: Bool)) -> CGFloat {
        let panel = f.track * 10 / 9 + 24
        return f.chipBeside ? max(panel, WindAltitudeSlider.chipHeight) : panel + 10 + WindAltitudeSlider.chipHeight
    }

    func testTheWindSliderFitsTheWindow() {
        let iPad = WindAltitudeSlider.fit(maxHeight: 940, topInset: 150)
        XCTAssertEqual(iPad.track, WindAltitudeSlider.fullTrack); XCTAssertFalse(iPad.chipBeside)
        let upright = WindAltitudeSlider.fit(maxHeight: 740, topInset: 160)
        XCTAssertEqual(upright.track, WindAltitudeSlider.fullTrack); XCTAssertFalse(upright.chipBeside)
        let onItsSide = WindAltitudeSlider.fit(maxHeight: 328, topInset: 96)
        XCTAssertTrue(onItsSide.chipBeside)
        XCTAssertGreaterThanOrEqual(onItsSide.track, WindAltitudeSlider.shortestTrack)
        XCTAssertLessThanOrEqual(96 + height(onItsSide), 328)
    }

    func testTheSliderFitsWheneverTheShortestOneWould() {
        for h in stride(from: 300, through: 1_100, by: 20) as StrideThrough<Int> {
            for top in stride(from: 96, through: 300, by: 12) as StrideThrough<Int> {
                let f = WindAltitudeSlider.fit(maxHeight: CGFloat(h), topInset: CGFloat(top))
                if f.track > WindAltitudeSlider.shortestTrack {
                    XCTAssertLessThanOrEqual(CGFloat(top) + height(f), CGFloat(h), "\(h) \(top)")
                }
            }
        }
    }
}
