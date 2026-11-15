import XCTest
import UIKit
@testable import ATCTranscribe

/// Both chart engines rotate ownship by `course - 90`, so every shape must point EAST unrotated.
/// A shape that pointed up would draw the pilot's aeroplane 90° off its real track.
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
