import XCTest
@testable import ATCTranscribe

/// Reads a whole folder of FAA plates with this system's own PDF reader and writes every minimums line to a file,
/// to compare with the same run on another system or another build. Off unless asked for:
/// TEST_RUNNER_PLATE_DIR=<folder> TEST_RUNNER_PLATE_OUT=<file> [TEST_RUNNER_PLATE_PART=1/4]
final class PlateCorpusTests: XCTestCase {
    func testWriteEveryMinimumsLine() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["PLATE_DIR"], let out = env["PLATE_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_PLATE_DIR and TEST_RUNNER_PLATE_OUT to read a folder of plates")
        }
        let part = (env["PLATE_PART"] ?? "1/1").split(separator: "/").compactMap { Int($0) }
        guard part.count == 2, part[1] > 0 else { return XCTFail("PLATE_PART must look like 1/4") }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.uppercased().hasSuffix(".PDF") }.sorted()
            .enumerated().filter { $0.offset % part[1] == part[0] - 1 }.map(\.element)
        XCTAssertFalse(names.isEmpty, dir)
        var lines: [String] = []
        for name in names {
            autoreleasepool { lines += Self.read(name, in: dir) }
        }
        try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }

    private static func read(_ name: String, in dir: String) -> [String] {
        let e = PlateMinimaReader.extract(pdfAt: URL(fileURLWithPath: dir).appendingPathComponent(name))
        let p = PlateMinimaParser.parse(words: e.bandWords, notesText: e.notesText,
                                        airport: "K", approachName: name, cycle: "corpus")
        guard let m = p.minima else { return ["\(name)|none|\(p.refusals.count)"] }
        return ["\(name)|\(m.rows.count)|\(p.refusals.count)"] + m.rows.map { row in
            let cells = PlateMinima.Category.allCases.compactMap { c in
                row.values[c].map { "\(c.rawValue):\($0.altitudeFtMSL ?? 0)/\($0.visibility?.label ?? "-")/\($0.heightAboveFt ?? 0)" }
            }
            return "\(name)|\(row.kind)|\(row.label)|\(cells.joined(separator: " "))"
        }
    }
}
