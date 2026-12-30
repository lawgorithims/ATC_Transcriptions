import XCTest
import Network
import MapKit
@testable import ATCTranscribe

/// What makes the map open quickly: one connection for many tiles, and no requests for tiles that cannot exist.
final class MapTileServingTests: XCTestCase {

    private func base(_ name: String) throws -> (MBTilesReader, String) {
        let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "mbtiles", subdirectory: "basemap")
                                ?? Bundle.main.url(forResource: name, withExtension: "mbtiles"), "\(name) is not in the app")
        return (try XCTUnwrap(MBTilesReader(path: url.path)), url.path)
    }

    /// The map never asks outside a base's box, so a tile left out of it would be a hole in the chart.
    func testNoBundledTileFallsOutsideItsBox() throws {
        for name in ["vfr_base", "ifrlow_base", "ifrhigh_base", "terrain_base"] {
            let (r, _) = try base(name)
            let e = try XCTUnwrap(r.tileExtent(), name)
            var seen = 0
            for z in r.minZoom...min(r.maxZoom, 8) {
                let n = Double(1 << z)
                func lat(_ y: Int) -> Double { atan(sinh(.pi * (1 - 2 * Double(y) / n))) * 180 / .pi }
                for x in 0..<(1 << z) { for y in 0..<(1 << z) where r.tileData(z: z, x: x, y: y) != nil {
                    seen += 1
                    let left = Double(x) / n * 360 - 180, right = Double(x + 1) / n * 360 - 180
                    // A box across the 180th meridian starts below -180: a tile past its start is met once around.
                    let turn = right > e.west + 360 + 1e-6 ? 360.0 : 0, w = left - turn, east = right - turn
                    // Below the level the box is measured at, a tile must meet it; above, it must be inside it.
                    XCTAssertTrue(w < e.east && east > e.west && lat(y + 1) < e.north && lat(y) > e.south, "\(name) \(z)/\(x)/\(y)")
                    guard z >= MBTilesReader.extentZoom else { continue }
                    XCTAssertTrue(w >= e.west - 1e-6 && east <= e.east + 1e-6 && lat(y + 1) >= e.south - 1e-6 && lat(y) <= e.north + 1e-6,
                                  "\(name) \(z)/\(x)/\(y) is cut by the box")
                } }
            }
            XCTAssertGreaterThan(seen, 200, name)
        }
    }

    /// Every tile in the box that the file lacks is a request the map makes, and waits for, with the country in view.
    /// The charts reach from Guam to the Caribbean, so the box has to cross the 180th meridian to stay small.
    func testTheBoxIsMuchSmallerThanTheDeclaredWorld() throws {
        for name in ["vfr_base", "ifrlow_base", "ifrhigh_base"] {
            let r = try base(name).0, z = MBTilesReader.extentZoom, n = Double(1 << z)
            let e = try XCTUnwrap(r.tileExtent(), name)
            XCTAssertLessThan(e.east, -50, name); XCTAssertLessThan(e.east - e.west, 200, name)
            XCTAssertGreaterThan(e.south, -30, name); XCTAssertLessThan(e.north, 80, name)
            func row(_ lat: Double) -> Double { (1 - asinh(tan(lat * .pi / 180)) / .pi) / 2 * n }
            let cells = (e.east - e.west) / 360 * n * (row(e.south) - row(e.north))
            XCTAssertLessThan(cells - Double(r.tileCount(z: z)), 600, "\(name) asks for too many tiles it does not have")
        }
    }

    func testTheShortestSpanMayCrossThe180thMeridian() {
        func span(_ c: [Int]) -> [Int]? { MBTilesReader.columnSpan(c, of: 64).map { [$0.first, $0.last] } }
        XCTAssertEqual(span([1, 5, 21]), [1, 21])
        XCTAssertEqual(span([0, 1, 21, 57, 63]), [-7, 21])
        XCTAssertEqual(span([9]), [9, 9])
        XCTAssertEqual(span([0, 32]), [0, 32], "no shorter way around: stay plain")
        XCTAssertNil(span([]))
    }

    func testAHeadIsCompleteOnlyAtItsBlankLine() {
        XCTAssertNil(MBTilesHTTPServer.headEnd(Data("GET /1/2/3 HTTP/1.1\r\nHost: a\r\n".utf8)))
        let two = Data("GET /a HTTP/1.1\r\n\r\nGET /b".utf8)
        XCTAssertEqual(MBTilesHTTPServer.headEnd(two), 19)
    }

    // MARK: over a real socket

    private final class Client {
        let c: NWConnection
        private let lock = NSLock()
        private var data = Data(), over = false
        init(port: UInt16) {
            c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            c.start(queue: .global()); read()
        }
        private func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, done, err in
                guard let self else { return }
                self.lock.lock(); if let d { self.data += d }; let end = done || err != nil; self.over = end; self.lock.unlock()
                if !end { self.read() }
            }
        }
        func send(_ s: String) { c.send(content: Data(s.utf8), completion: .contentProcessed { _ in }) }
        var closed: Bool { lock.lock(); defer { lock.unlock() }; return over }
        var answers: Int { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self).components(separatedBy: "HTTP/1.1 ").count - 1 }
        var hits: Int { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self).components(separatedBy: "HTTP/1.1 200").count - 1 }
    }

    private func until(_ what: String, _ done: @escaping () -> Bool) {
        let e = expectation(for: NSPredicate { _, _ in done() }, evaluatedWith: nil); e.expectationDescription = what
        wait(for: [e], timeout: 10)
    }

    private func started() throws -> (MBTilesHTTPServer, UInt16) {
        let s = MBTilesHTTPServer(), up = expectation(description: "listening")
        s.setBaseReaders(["vfr": try base("vfr_base").0])
        s.start { _ in up.fulfill() }
        wait(for: [up], timeout: 10)
        return (s, s.port)
    }

    func testOneConnectionServesManyTiles() throws {
        let (s, port) = try started(); defer { s.stop() }
        let c = Client(port: port)
        c.send("GET /base/vfr/0/0/0 HTTP/1.1\r\nHost: x\r\n\r\n")
        until("first tile") { c.hits == 1 }
        c.send("GET /base/none/3/1/2 HTTP/1.1\r\n\r\n")          // a miss must not end the connection
        until("a miss is answered") { c.answers == 2 }
        c.send("GET /base/vfr/1/0/0 HTTP/1.1\r\nHo")               // a head that arrives in two pieces
        Thread.sleep(forTimeInterval: 0.2); XCTAssertEqual(c.answers, 2)
        c.send("st: x\r\n\r\nGET /base/vfr/0/0/0 HTTP/1.1\r\n\r\n")  // …with the next request behind it
        until("both are answered") { c.hits == 3 }
        XCTAssertFalse(c.closed)
    }

    func testStoppingClosesOpenConnections() throws {
        let (s, port) = try started()
        let c = Client(port: port)
        c.send("GET /base/vfr/0/0/0 HTTP/1.1\r\n\r\n"); until("tile") { c.hits == 1 }
        s.stop()
        until("closed with the server") { c.closed }
    }

    func testAHeadThatNeverEndsIsDropped() throws {
        let (s, port) = try started(); defer { s.stop() }
        let c = Client(port: port)
        c.send("GET /" + String(repeating: "a", count: MBTilesHTTPServer.maxRequestBytes + 10))
        until("dropped") { c.closed }
        XCTAssertEqual(c.answers, 0)
    }
}
