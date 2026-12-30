import XCTest
@testable import ATCTranscribe

/// Reads a whole folder of FAA plates with this system's own PDF reader and writes every minimums line to a file,
/// to compare with the same run on another system or another build. Off unless asked for:
/// TEST_RUNNER_PLATE_DIR=<folder> TEST_RUNNER_PLATE_OUT=<file> [TEST_RUNNER_PLATE_PART=1/4]
///
/// Each line is `plate|kind|name with its marks|cells|condition`. The condition is empty for the main table. A block
/// that lost a line, or all of them, also gets a line of its own, so that nothing conditional goes unlisted.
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
        var out = ["\(name)|\(m.rows.count + m.conditionals.map(\.rows.count).reduce(0, +))|\(p.refusals.count)"]
        out += m.rows.map { line($0, plate: name, condition: "") }
        for block in m.conditionals {
            out += block.rows.map { line($0, plate: name, condition: block.heading) }
            if block.isIncomplete { out.append("\(name)|incomplete|||\(block.heading)") }
        }
        return out
    }

    private static func line(_ row: PlateMinima.Row, plate: String, condition: String) -> String {
        let cells = PlateMinima.Category.allCases.compactMap { c in
            row.values[c].map { v in
                v.isNA ? "\(c.rawValue):NA"
                    : "\(c.rawValue):\(v.altitudeFtMSL ?? 0)/\(v.visibility?.label ?? "-")/\(v.heightAboveFt ?? 0)"
            }
        }
        return "\(plate)|\(row.kind)|\(row.name)|\(cells.joined(separator: " "))|\(condition)"
    }
}
