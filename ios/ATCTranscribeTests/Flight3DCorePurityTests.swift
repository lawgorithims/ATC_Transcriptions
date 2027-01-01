import XCTest
@testable import ATCTranscribe

/// The Flight 3D core must stay a thing that compiles with Foundation alone.
///
/// Three consumers depend on that: the Linux harness that tests it, the macOS probe tool that compiles the
/// whole `Core` folder, and the app. One `import UIKit`, one use of an app type or one read of the clock in
/// `Core/Flight3D` breaks the first two silently until someone runs them, so these tests read the folder as
/// text on every run.
///
/// The scans match IDENTIFIERS, not text: comments and the contents of string literals are stripped first,
/// because the wording the core is obliged to print contains the very words ("TFR", "Airspace") that are
/// app type names. `testStripperSelfTest` pins that behaviour.
///
/// Every test goes through `requireRepoIOSDir()`: if the folder cannot be found the test FAILS. A scan that
/// skipped would say "clean" about files it never opened.
final class Flight3DCorePurityTests: XCTestCase {

    /// App and platform names a core file may not use as an identifier (convention 3 of the build spec).
    private static let forbiddenNames = [
        "Coord", "Aircraft", "Airspace", "TFR", "TFRArea", "DeviceFix", "Geo", "TerrainElevation", "Palette",
        "AppModel", "OwnAltitudes", "TrafficAltitude", "GPSReadout", "simd", "SIMD3", "SIMD4", "CGFloat",
        "CGPoint", "CGSize", "UIColor", "Bundle.main", "DispatchQueue", "Date()",
    ]

    /// Ways to read a clock. Time enters the core as a `TimeInterval` argument and no other way.
    private static let clockReads = ["Date(", "CFAbsoluteTime", "DispatchTime", "ProcessInfo"]

    private static let expectedFileCount = 16

    private func coreFiles(file: StaticString = #filePath, line: UInt = #line) throws -> [Flight3DTestSupport.SourceFile] {
        try Flight3DTestSupport.swiftFiles(in: Flight3DTestSupport.coreFolder, file: file, line: line)
    }

    /// The forbidden names found in `source` as identifiers, after stripping comments and string contents.
    private func forbiddenNames(in source: String) -> [String] {
        let code = Flight3DTestSupport.strippedOfCommentsAndStrings(source)
        return Self.forbiddenNames.filter { Flight3DTestSupport.containsWord($0, in: code) }
    }

    func testCoreHasSixteenFiles() throws {
        let names = try coreFiles().map(\.name)
        XCTAssertEqual(names.count, Self.expectedFileCount, "the core is one file per contract banner: \(names)")
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("Flight3D") }, "every core file is named after its Flight3D type")
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testCoreImportsFoundationOnly() throws {
        for source in try coreFiles() {
            let code = Flight3DTestSupport.strippedOfCommentsAndStrings(source.text)
            let imports = code.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("import ") || $0.contains(" import ") }
            XCTAssertEqual(imports, ["import Foundation"], "\(source.name) must import Foundation and nothing else")
        }
    }

    func testCoreNamesNoAppType() throws {
        let files = try coreFiles()
        XCTAssertFalse(files.isEmpty)
        for source in files {
            XCTAssertEqual(forbiddenNames(in: source.text), [],
                           "\(source.name) names an app or platform type; the core is Foundation only")
        }
    }

    /// The scan must see through wording and must not see through code.
    func testStripperSelfTest() {
        XCTAssertEqual(forbiddenNames(in: #"let a = "TFR Airspace" // Coord"#), [],
                       "words inside a string literal or a comment are not identifiers")
        XCTAssertEqual(forbiddenNames(in: "let x: TFR"), ["TFR"])
        XCTAssertEqual(forbiddenNames(in: "let p: Palette? = nil"), ["Palette"])

        XCTAssertEqual(forbiddenNames(in: "let c: F3Coord; let q: Flight3DPalette; var airspace = 0; let g = Flight3DGeo.self"), [],
                       "a longer identifier that contains a forbidden name is not that name")
        XCTAssertEqual(forbiddenNames(in: "/* Geo /* nested Coord */ still a comment: Aircraft */ let z = 1"), [])
        XCTAssertEqual(forbiddenNames(in: #"let s = "age \(Date()) s""#), ["Date()"],
                       "code inside an interpolation is code")
        XCTAssertEqual(forbiddenNames(in: ##"let s = "a \"quoted\" Coord" + #"raw "Geo" \n"# + "\\""##), [],
                       "escaped quotes and raw strings do not end a literal early")
        XCTAssertEqual(forbiddenNames(in: "let s = \"\"\"\n  Airspace \"TFR\" on\n  two lines\n  \"\"\"\nlet t: CGFloat = 0"),
                       ["CGFloat"], "a multi-line literal is stripped whole and the code after it is still read")
        XCTAssertEqual(forbiddenNames(in: "let b = Bundle.main; let d = DispatchQueue.main; import simd"),
                       ["simd", "Bundle.main", "DispatchQueue"])

        let stripped = Flight3DTestSupport.strippedOfCommentsAndStrings("a // one\n\"two\"\n/* three\n */ b")
        XCTAssertEqual(stripped.split(separator: "\n", omittingEmptySubsequences: false).count, 4,
                       "line numbers survive stripping")
        let literals = Flight3DTestSupport.stringLiterals(in: "let a = \"one\"\nlet b = \"two \\(a) three\"")
        XCTAssertEqual(literals.map(\.text), ["one", "two ", " three"])
        XCTAssertEqual(literals.map(\.line), [1, 2, 2])
    }

    func testCoreReadsNoClock() throws {
        for source in try coreFiles() {
            let code = Flight3DTestSupport.strippedOfCommentsAndStrings(source.text)
            let found = Self.clockReads.filter { Flight3DTestSupport.containsWord($0, in: code) }
            XCTAssertEqual(found, [], "\(source.name) reads a clock; time enters the core as a TimeInterval argument")
        }
    }

    /// The one line allowed to hold the banned words is the line that declares them.
    func testNoBannedWordInCoreStringLiterals() throws {
        let banned = Flight3DWording.bannedWords.map { $0.lowercased() }
        XCTAssertFalse(banned.isEmpty)
        var literalCount = 0
        for source in try coreFiles() {
            let lines = source.text.split(separator: "\n", omittingEmptySubsequences: false)
            for literal in Flight3DTestSupport.stringLiterals(in: source.text) {
                let declaresTheList = literal.line >= 1 && literal.line <= lines.count
                    && lines[literal.line - 1].contains("static let bannedWords")
                if declaresTheList { continue }
                literalCount += 1
                let text = literal.text.lowercased()
                for word in banned {
                    XCTAssertFalse(text.contains(word), "\(source.name):\(literal.line) says \"\(word)\": \(literal.text)")
                }
            }
        }
        XCTAssertGreaterThan(literalCount, 40, "the wording file alone holds more literals than this: the scan read nothing")
    }

    /// `assert` only in the core: a release build must never trap on a value that came from a feed. The
    /// `preconditionFailure("WPn")` bodies are the placeholders of work packages not yet landed; while any
    /// remains this test is skipped, and it runs (and must pass) once the last one is replaced.
    func testNoPreconditionLeftInCore() throws {
        let files = try coreFiles()
        let stubbed = files.filter { $0.text.contains("preconditionFailure(\"WP") }.map(\.name)
        if !stubbed.isEmpty {
            throw XCTSkip("work-package placeholders remain in \(stubbed.count) file(s): \(stubbed.joined(separator: ", "))")
        }
        for source in files {
            let code = Flight3DTestSupport.strippedOfCommentsAndStrings(source.text)
            XCTAssertFalse(code.contains("precondition("), "\(source.name) uses precondition; the core asserts and guards")
            XCTAssertFalse(code.contains("preconditionFailure("), "\(source.name) uses preconditionFailure")
        }
    }
}
