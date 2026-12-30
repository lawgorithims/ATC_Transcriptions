import XCTest
import UIKit
import MapKit
@testable import ATCTranscribe

/// Both chart engines rotate ownship by `course - 90`, so every shape must point EAST unrotated.
/// A shape that pointed up would draw the pilot's airplane 90° off its real track.
final class OwnshipIconTests: XCTestCase {

    func testDefaultIsArrowhead() {
        XCTAssertEqual(OwnshipIconStyle.defaultStyle, .arrowhead)
    }

    func testEveryStyleRendersAndPointsEast() throws {
        for style in OwnshipIconStyle.allCases where style != .disc && style != .ring {
            let img = style.image(fill: .systemBlue, d: 32)
            XCTAssertEqual(img.size, CGSize(width: 32, height: 32), "\(style)")
            let (east, west, north, south) = try Self.inkByHalf(img)
            XCTAssertGreaterThan(east + west, 0, "\(style) drew nothing")
            // The nose and the narrowing tail make the outline asymmetric east–west only: the
            // north and south halves are mirror images. A shape left nose-up would flip that.
            XCTAssertEqual(Double(north), Double(south), accuracy: Double(north + south) * 0.08 + 2,
                           "\(style) is not symmetric about the east–west axis — is it pointing east?")
            XCTAssertNotEqual(east, west, "\(style)")
        }
        // The arrowhead's ink is concentrated toward its tail (west): the tip is a point.
        let (e, w, _, _) = try Self.inkByHalf(OwnshipIconStyle.arrowhead.image(fill: .systemBlue, d: 32))
        XCTAssertLessThan(e, w, "arrowhead should taper to its nose in the east")
    }

    /// With no course the symbol must not point anywhere, whatever shape is picked.
    func testTheNoCourseSymbolHasNoDirection() throws {
        let (e, w, n, s) = try Self.inkByHalf(OwnshipIconStyle.dotImage(fill: .systemBlue, d: 32))
        XCTAssertGreaterThan(e, 0)
        XCTAssertEqual(Double(e), Double(w), accuracy: Double(e + w) * 0.05)
        XCTAssertEqual(Double(n), Double(s), accuracy: Double(n + s) * 0.05)
        XCTAssertEqual(Double(e), Double(n), accuracy: Double(e + n) * 0.05)
    }

    /// The classic map: a dot until there is a course, then hold the last course through a gap.
    @MainActor func testClassicMapHoldsTheLastCourse() throws {
        let mv = MKMapView()
        let c = ChartMapView.Coordinator()
        let here = Coord(lat: 42, lon: -71)
        func course(_ d: Double?) throws -> Double {
            c.syncDynamic(mv, aircraft: [], ownship: here, ownshipCourse: d)
            return try XCTUnwrap(mv.annotations.compactMap { $0 as? OwnshipAnnotation }.first).course
        }
        XCTAssertLessThan(try course(nil), 0, "no course yet")
        XCTAssertEqual(try course(270), 270)
        XCTAssertEqual(try course(nil), 270, "a gap in the course must not swing the nose")
        c.syncDynamic(mv, aircraft: [], ownship: nil)
        XCTAssertLessThan(try course(nil), 0, "a lost fix forgets it")
    }

    func testCurrentFollowsStoredSetting() {
        let key = OwnshipIconStyle.storageKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(OwnshipIconStyle.jet.rawValue, forKey: key)
        XCTAssertEqual(OwnshipIconStyle.current, .jet)
        UserDefaults.standard.set("not-a-style", forKey: key)
        XCTAssertEqual(OwnshipIconStyle.current, .arrowhead)
    }

    /// Count of opaque pixels in each half of the image.
    private static func inkByHalf(_ img: UIImage) throws -> (Int, Int, Int, Int) {
        let cg = try XCTUnwrap(img.cgImage)
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var e = 0, wst = 0, n = 0, s = 0
        for y in 0..<h { for x in 0..<w where px[(y * w + x) * 4 + 3] > 128 {
            if x >= w / 2 { e += 1 } else { wst += 1 }
            if y < h / 2 { n += 1 } else { s += 1 }
        } }
        return (e, wst, n, s)
    }
}
