import XCTest
@testable import ATCTranscribe

/// The Flight 3D platform layer, read as text.
///
/// Nothing in `UI/Flight3D` can be compiled where these tests run: it needs Metal, SwiftUI and the whole app.
/// So the rules that would otherwise wait for a Mac to be noticed are checked here against the source
/// itself, on every run: that the 3D view stands apart from the chart engine, that one file alone speaks
/// to the traffic-altitude code it is stacked on, that no sentence on screen uses a word the feature may
/// not claim, that every control can be found by a UI test, that nothing is published from a view body,
/// and that the terrain read stays off the main thread.
///
/// Where a rule is "this name does not occur", the RAW text is searched, comments included: a comment that
/// names the chart engine's types is one edit away from a line of code that does. Where a rule is about a
/// declaration, comments and string contents are stripped first.
///
/// Every test goes through `requireRepoIOSDir()`: if the folder cannot be found the test FAILS. A scan
/// that skipped would say "clean" about files it never opened.
final class Flight3DPlatformScanTests: XCTestCase {

    private typealias Support = Flight3DTestSupport

    private static let bridgeFile = "Flight3DBridge.swift"

    /// The platform layer, file by file. A scan of a folder that has lost one of them proves nothing about it.
    private static let expectedFiles = [
        "Flight3DBridge.swift", "Flight3DChrome.swift", "Flight3DController.swift", "Flight3DMetalView.swift",
        "Flight3DRenderer.swift", "Flight3DScreen.swift",
    ]

    /// Convention 11 of the build spec: every control, and every element a UI test reads.
    private static let identifiers = [
        "map-3d-toggle", "layer-3d-view", "flight3d-strip", "flight3d-exit", "flight3d-camera-mode", "flight3d-range",
        "flight3d-info", "flight3d-status", "flight3d-layer-line", "flight3d-cover", "flight3d-cover-exit",
        "flight3d-info-sheet", "map-engine-3d",
    ]

    /// The traffic-altitude names of the change this feature is stacked on.
    private static let stackedNames = ["TrafficAltitude", "OwnAltitudes", "ownAltitudes"]

    private func platformFiles(file: StaticString = #filePath, line: UInt = #line) throws -> [Support.SourceFile] {
        let files = try Support.swiftFiles(in: Support.platformFolder, file: file, line: line)
        let names = Set(files.map(\.name))
        for expected in Self.expectedFiles {
            XCTAssertTrue(names.contains(expected), "\(expected) is missing from \(Support.platformFolder)", file: file, line: line)
        }
        return files
    }

    private func bridge(file: StaticString = #filePath, line: UInt = #line) throws -> Support.SourceFile {
        let files = try platformFiles(file: file, line: line)
        return try XCTUnwrap(files.first { $0.name == Self.bridgeFile }, "the bridge file is missing", file: file, line: line)
    }

    /// The code lines of `source` (comments and string contents removed) with their surrounding blanks trimmed.
    private func codeLines(_ source: String) -> [String] {
        Support.strippedOfCommentsAndStrings(source).split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// True when the declaration on the one code line that starts with `declaration` is marked `@MainActor`,
    /// on that line or on the attribute line above it. nil when there is not exactly one such line.
    private func isMainActor(declarationStarting declaration: String, in source: String) -> Bool? {
        let lines = codeLines(source)
        let found = lines.indices.filter { index in
            let line = lines[index]
            guard let range = line.range(of: declaration) else { return false }
            // Only modifiers and attributes may stand before the declaration on its line.
            return line[..<range.lowerBound].split(separator: " ").allSatisfy { word in
                word.hasPrefix("@") || ["private", "fileprivate", "internal", "public", "final", "nonisolated"].contains(String(word))
            }
        }
        guard found.count == 1, let at = found.first else { return nil }
        if lines[at].contains("@MainActor") { return true }
        // Bounded by the file: walk up over the blank lines that comments leave behind.
        var above = at - 1
        while above >= 0, lines[above].isEmpty { above -= 1 }
        return above >= 0 && lines[above].hasPrefix("@") && lines[above].contains("@MainActor")
    }

    // MARK: - 9.3

    /// The 3D view is not a layer of the chart engine and borrows nothing from it. It is mounted INSTEAD of
    /// the chart, so a platform file that named the engine's types would be reaching for a view that does
    /// not exist while its own is up. The chart's own lint also scans only files that import the engine;
    /// none of these may become one.
    func testPlatformFilesNeverNameMapLibre() throws {
        let files = try platformFiles()
        XCTAssertGreaterThanOrEqual(files.count, Self.expectedFiles.count)
        for source in files {
            XCTAssertFalse(source.text.isEmpty, "\(source.name) was read as empty")
            for name in ["MLN", "MapLibre"] {
                XCTAssertFalse(source.text.contains(name), "\(source.name) names the chart engine (\(name))")
            }
        }
    }

    /// The bridge is the one file that converts app values, and so the one file that depends on the
    /// traffic-altitude change this feature is stacked on. If that change moves, one file moves with it.
    func testOnlyBridgeNamesPR19Symbols() throws {
        let files = try platformFiles()
        for source in files where source.name != Self.bridgeFile {
            for name in Self.stackedNames {
                XCTAssertFalse(source.text.contains(name), "\(source.name) names \(name): only the bridge may")
            }
        }
        // The names are spelled as the bridge really uses them, or the check above finds nothing by mistake.
        let code = Support.strippedOfCommentsAndStrings(try bridge().text)
        for name in Self.stackedNames {
            XCTAssertTrue(Support.containsWord(name, in: code), "the bridge no longer uses \(name): is the name still right?")
        }
    }

    func testNoBannedWordInPlatformStringLiterals() throws {
        let banned = Flight3DWording.bannedWords.map { $0.lowercased() }
        XCTAssertFalse(banned.isEmpty)
        var literalCount = 0
        for source in try platformFiles() {
            for literal in Support.stringLiterals(in: source.text) {
                literalCount += 1
                let text = literal.text.lowercased()
                for word in banned {
                    XCTAssertFalse(text.contains(word), "\(source.name):\(literal.line) says \"\(word)\": \(literal.text)")
                }
            }
        }
        XCTAssertGreaterThan(literalCount, 60, "the identifiers and assertion messages alone are more than this: the scan read nothing")
    }

    /// Each identifier stands in the platform layer as a whole string literal, spelled exactly: a UI test
    /// finds a control by that string and by nothing else.
    func testEveryControlHasAnIdentifier() throws {
        var literals = Set<String>()
        for source in try platformFiles() {
            for literal in Support.stringLiterals(in: source.text) { literals.insert(literal.text) }
        }
        XCTAssertEqual(Set(Self.identifiers).count, Self.identifiers.count)
        for id in Self.identifiers {
            XCTAssertTrue(literals.contains(id), "no platform file holds the identifier \"\(id)\"")
        }
    }

    /// Two traps by name. A `TimelineView` content closure is a view body, and the watchdog publishes: it
    /// runs from a timer callback instead. And the chart's altitude text is a function of the airspace
    /// label annotation, not of the chart view; the wrong spelling compiles nowhere.
    func testNoTimelineViewAndNoAltTextOnChartMapView() throws {
        for source in try platformFiles() {
            XCTAssertFalse(source.text.contains("TimelineView"), "\(source.name) names TimelineView")
            XCTAssertFalse(source.text.contains("ChartMapView.altText"), "\(source.name) calls altText on the chart view")
        }
        let code = Support.strippedOfCommentsAndStrings(try bridge().text)
        XCTAssertTrue(code.contains("AirspaceLabelAnnotation.altText("), "the bridge writes limits in the chart's own altitude text")
    }

    /// The terrain read of a scene build runs in a detached task. Marking the bridge `@MainActor` as a
    /// whole would compile, and would silently move that read onto the main thread.
    func testBridgeEnumIsNotMainActorAsAWhole() throws {
        let source = try bridge().text
        XCTAssertEqual(isMainActor(declarationStarting: "enum Flight3DBridge {", in: source), false,
                       "the bridge enum must be declared once, on a line of its own, and not be @MainActor")
        XCTAssertEqual(isMainActor(declarationStarting: "static func terrainWindow(", in: source), false,
                       "terrainWindow must be declared once and carry no @MainActor")
        XCTAssertFalse(codeLines(source).contains { $0.hasPrefix("@MainActor extension Flight3DBridge") },
                       "an isolated extension would isolate what is moved into it")
        // The functions that read the model ARE isolated: this is what shows the check can see the mark.
        XCTAssertEqual(isMainActor(declarationStarting: "static func sourceKey(", in: source), true)
        XCTAssertEqual(isMainActor(declarationStarting: "static func sceneRequest(", in: source), true)

        XCTAssertEqual(isMainActor(declarationStarting: "enum Flight3DBridge {", in: "@MainActor\n/// why\nenum Flight3DBridge {\n}"), true,
                       "a mark on the line above, across a comment, is a mark")
        XCTAssertEqual(isMainActor(declarationStarting: "enum Flight3DBridge {", in: "@MainActor enum Flight3DBridge {\n}"), true)
        XCTAssertEqual(isMainActor(declarationStarting: "enum Flight3DBridge {", in: "// @MainActor\nenum Flight3DBridge {\n}"), false,
                       "a mark inside a comment is not a mark")
        XCTAssertNil(isMainActor(declarationStarting: "enum Flight3DBridge {", in: "struct Other {}"))
    }

    // MARK: - The platform's own error rules (convention 8)

    /// The platform never traps on purpose outside the one initialiser UIKit obliges it to declare, and
    /// never force-tries.
    func testFatalErrorOnlyInInitCoderAndNoForceTry() throws {
        for source in try platformFiles() {
            let lines = codeLines(source.text)
            for (index, line) in lines.enumerated() {
                XCTAssertFalse(line.contains("try!"), "\(source.name):\(index + 1) force-tries")
                XCTAssertFalse(line.contains("preconditionFailure(") || line.contains("precondition("),
                               "\(source.name):\(index + 1) uses a precondition: the platform asserts and falls back")
                if line.contains("fatalError(") {
                    XCTAssertTrue(line.contains("init(coder"), "\(source.name):\(index + 1) traps outside init(coder:)")
                }
            }
        }
    }
}
