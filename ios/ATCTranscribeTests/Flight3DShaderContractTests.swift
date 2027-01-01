import XCTest
@testable import ATCTranscribe

/// The Flight 3D shader and the Swift that feeds it agree only by convention, and no compiler checks it.
///
/// The core writes a frame as bare floats: eight to a vertex, sixty-four to a uniform block, each value at
/// an offset from `Flight3DUniformSlot`. `Flight3DShaders.metal` reads the same bytes through two structs
/// written in another language. Move a field on one side and the picture turns to nonsense with nothing
/// failing to build. The renderer, for its part, finds the shader's functions by NAME, at run time.
///
/// So these tests read the three platform files as text and pin each of those handshakes, plus the two
/// single-source rules the design leans on: the sample count comes from one constant, and a frame slot is
/// taken and released by one function. They run wherever the repository is, with no GPU and no Metal
/// compiler; the shader is only COMPILED by the macOS job, where `Flight3DRendererTests` then draws with it.
///
/// Every test goes through `requireRepoIOSDir()`: a scan that could not find its files must fail, not skip.
final class Flight3DShaderContractTests: XCTestCase {

    private static let shaderPath = Flight3DTestSupport.platformFolder + "/Flight3DShaders.metal"
    private static let rendererPath = Flight3DTestSupport.platformFolder + "/Flight3DRenderer.swift"
    private static let metalViewPath = Flight3DTestSupport.platformFolder + "/Flight3DMetalView.swift"

    /// Floats each shader type occupies in a struct with no padding. The vertex struct is built from the
    /// packed types (alignment 4) and the uniform struct from `float4` and `float4x4` only (size a multiple
    /// of their alignment, 16), which is what makes "sum of the sizes" the true offset in both.
    private static let floatsPerType = ["float": 1, "packed_float3": 3, "packed_float4": 4, "float4": 4, "float4x4": 16]

    /// One `head { body }` at the top level of the shader: a struct or a function.
    private struct Declaration {
        let head: String
        let body: String

        var isStruct: Bool { head.hasPrefix("struct ") }
        var isFunction: Bool { !isStruct && head.contains("(") }
        /// `vertex`, `fragment`, `static`, ... for a function; `struct` for a struct.
        var keyword: String { head.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "" }
        /// The struct's name, or the function's: the identifier just before its parameter list.
        var name: String {
            if isStruct { return head.split(whereSeparator: \.isWhitespace).dropFirst().first.map(String.init) ?? "" }
            let beforeParameters = head.prefix { $0 != "(" }
            return beforeParameters.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
        }
    }

    /// One member of a shader struct: `float4 spare[4]` is type `float4`, name `spare`, count 4.
    private struct Field: Equatable {
        let type: String
        let name: String
        let count: Int
    }

    // MARK: - reading

    /// The file's text with comments removed and string contents emptied, so that only code is matched.
    /// The stripper was written for Swift; the shader's comment syntax is the same and it has no strings.
    private func code(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        Flight3DTestSupport.strippedOfCommentsAndStrings(try text(path, file: file, line: line))
    }

    private func text(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let url = try Flight3DTestSupport.requireRepoIOSDir(file: file, line: line).appendingPathComponent(path)
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            XCTFail("cannot read \(path): \(error)", file: file, line: line)
            throw error
        }
    }

    /// The structs and functions of the shader, in file order. Fails when the braces do not balance, which
    /// is also the cheapest sign of a damaged file.
    private func shaderDeclarations(file: StaticString = #filePath, line: UInt = #line) throws -> [Declaration] {
        let source = try code(Self.shaderPath, file: file, line: line)
        var found: [Declaration] = []
        var depth = 0
        var head = ""
        var body = ""
        for character in source {
            switch character {
            case "{":
                if depth > 0 { body.append(character) }
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    found.append(Declaration(head: head.trimmingCharacters(in: .whitespacesAndNewlines), body: body))
                    head = ""
                    body = ""
                } else {
                    body.append(character)
                }
            case ";" where depth == 0:
                head = ""
            default:
                if depth == 0 { head.append(character) } else { body.append(character) }
            }
            if depth < 0 { break }
        }
        guard depth == 0 else {
            XCTFail("the braces of Flight3DShaders.metal do not balance", file: file, line: line)
            throw Flight3DTestSupport.Failure(description: "unbalanced braces in the shader")
        }
        return found
    }

    private func fields(ofStruct name: String, file: StaticString = #filePath, line: UInt = #line) throws -> [Field] {
        let structs = try shaderDeclarations(file: file, line: line).filter { $0.isStruct && $0.name == name }
        guard structs.count == 1, let body = structs.first?.body else {
            XCTFail("Flight3DShaders.metal must define struct \(name) exactly once", file: file, line: line)
            throw Flight3DTestSupport.Failure(description: "struct \(name) not found once")
        }
        return body.split(separator: ";").compactMap { member -> Field? in
            let words = member.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2 else { return nil }
            let declarator = words[1].split(separator: "[", maxSplits: 1).map(String.init)
            let count = declarator.count == 2 ? Int(declarator[1].dropLast()) ?? 0 : 1
            return Field(type: words[0], name: declarator[0], count: count)
        }
    }

    /// The body of the Swift function whose declaration starts with `signature`, braces excluded.
    private func body(ofFunction signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature),
              let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        for index in source[open...].indices {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            if depth == 0 { return String(source[source.index(after: open) ..< index]) }
        }
        return nil
    }

    private func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    /// What is assigned to `name` wherever it is assigned, as written up to the end of the line. `name` is
    /// matched as a whole identifier (so `sampleCount` is not found inside `rasterSampleCount`), a member
    /// access counts (`d.name = x`), and a comparison (`==`) does not.
    private func assignments(to name: String, in source: String) -> [String] {
        var values: [String] = []
        var search = source.startIndex ..< source.endIndex
        while let hit = source.range(of: name, range: search) {
            search = hit.upperBound ..< source.endIndex
            let isWord: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "_" }
            if hit.lowerBound > source.startIndex, isWord(source[source.index(before: hit.lowerBound)]) { continue }
            let rest = source[hit.upperBound...].drop { $0 == " " }
            guard rest.first == "=", rest.dropFirst().first != "=" else { continue }
            values.append(rest.dropFirst().prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces))
        }
        return values
    }

    // MARK: - the vertex and uniform layouts

    func testVertexStructIsThreeFieldsThirtyTwoBytes() throws {
        let fields = try fields(ofStruct: "Flight3DVertexIn")
        XCTAssertEqual(fields, [Field(type: "packed_float3", name: "position", count: 1),
                                Field(type: "packed_float4", name: "color", count: 1),
                                Field(type: "float", name: "aux", count: 1)],
                       "the vertex is x y z | r g b a | aux, in the packed types so that nothing is padded")
        let floats = fields.reduce(0) { $0 + (Self.floatsPerType[$1.type] ?? 0) * $1.count }
        XCTAssertEqual(floats, Flight3DLimits.vertexFloats)
        XCTAssertEqual(floats * MemoryLayout<Float>.stride, Flight3DLimits.vertexBytes)
        XCTAssertEqual(Flight3DLimits.vertexBytes, 32)
    }

    func testUniformFieldOrderMatchesSlots() throws {
        let fields = try fields(ofStruct: "Flight3DUniforms")
        let slots: [(name: String, offset: Int)] = [
            ("viewProjection", Flight3DUniformSlot.viewProjection), ("fade", Flight3DUniformSlot.fade),
            ("ring", Flight3DUniformSlot.ring), ("grid", Flight3DUniformSlot.grid),
            ("aware", Flight3DUniformSlot.aware), ("hazeColor", Flight3DUniformSlot.hazeColor),
            ("gridColor", Flight3DUniformSlot.gridColor), ("cautionColor", Flight3DUniformSlot.cautionColor),
            ("warningColor", Flight3DUniformSlot.warningColor), ("spare", Flight3DUniformSlot.used),
        ]
        XCTAssertEqual(slots.map(\.offset), [0, 16, 20, 24, 28, 32, 36, 40, 44, 48], "the slots the spec fixes")
        XCTAssertEqual(fields.map(\.name), slots.map(\.name), "same fields, same order, `spare` last")
        var offset = 0
        for (field, slot) in zip(fields, slots) {
            XCTAssertTrue(field.type == "float4" || field.type == "float4x4",
                          "\(field.name) is \(field.type): any other type would bring padding into the block")
            XCTAssertEqual(offset, slot.offset, "\(field.name) starts at float \(offset) in the shader")
            offset += (Self.floatsPerType[field.type] ?? 0) * field.count
        }
        XCTAssertEqual(fields.first, Field(type: "float4x4", name: "viewProjection", count: 1))
        XCTAssertEqual(fields.last, Field(type: "float4", name: "spare", count: 4))
        XCTAssertEqual(offset, Flight3DLimits.uniformBlockFloats, "one block is 64 floats")
    }

    /// The clip-space block is bound at an offset of one block into the uniform buffer. The strictest
    /// rule any Metal target has for such an offset is a multiple of 256 bytes, so the block is 256 bytes
    /// on purpose.
    func testUniformBlockIsTwoHundredFiftySixBytes() {
        XCTAssertEqual(Flight3DLimits.uniformBlockFloats * MemoryLayout<Float>.stride, 256)
        XCTAssertEqual(Flight3DLimits.uniformBlockCount, 2, "block 0 world, block 1 clip")
        XCTAssertEqual(Flight3DFrame().uniforms.count, Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats)
    }

    // MARK: - the functions

    func testFunctionNamesExistAndArePrefixed() throws {
        let declarations = try shaderDeclarations()
        let functions = declarations.filter(\.isFunction)
        let structs = declarations.filter(\.isStruct)
        XCTAssertEqual(functions.filter { $0.keyword == "vertex" }.map(\.name), ["flight3dVertex"])
        XCTAssertEqual(Set(functions.filter { $0.keyword == "fragment" }.map(\.name)),
                       ["flight3dTerrainFragment", "flight3dSolidFragment"])
        XCTAssertGreaterThanOrEqual(functions.count, 3)
        XCTAssertEqual(structs.count, 3, "vertex in, uniforms, varyings")
        // The app's default Metal library is ONE namespace for every .metal file in the target.
        for function in functions {
            XCTAssertTrue(function.name.hasPrefix("flight3d"), "shader function \(function.name) lacks the flight3d prefix")
        }
        for type in structs {
            XCTAssertTrue(type.name.hasPrefix("Flight3D"), "shader struct \(type.name) lacks the Flight3D prefix")
        }
        XCTAssertEqual(Set(declarations.map(\.name)).count, declarations.count, "a name is defined twice")
    }

    func testEveryFragmentUsesStageIn() throws {
        let fragments = try shaderDeclarations().filter { $0.isFunction && $0.keyword == "fragment" }
        XCTAssertEqual(fragments.count, 2)
        for fragment in fragments {
            XCTAssertTrue(fragment.head.contains("Flight3DVaryings in [[stage_in]]"),
                          "\(fragment.name) must take the interpolated varyings")
            XCTAssertTrue(fragment.head.hasPrefix("fragment float4 "), "\(fragment.name) returns one colour")
        }
    }

    /// The renderer binds vertices at index 0 and the uniform block at index 1, for both stages.
    func testBufferIndicesAgreeBetweenShaderAndRenderer() throws {
        let functions = try shaderDeclarations().filter(\.isFunction)
        for function in functions where function.keyword == "vertex" {
            XCTAssertTrue(function.head.contains("*vertices [[buffer(0)]]"), "vertices are buffer 0")
            XCTAssertTrue(function.head.contains("&u [[buffer(1)]]"), "the uniform block is buffer 1")
        }
        for function in functions where function.keyword == "fragment" {
            XCTAssertTrue(function.head.contains("&u [[buffer(1)]]"), "\(function.name): the uniform block is buffer 1")
            XCTAssertFalse(function.head.contains("[[buffer(0)]]"), "\(function.name) reads no vertex buffer")
        }
        let renderer = try code(Self.rendererPath)
        XCTAssertEqual(occurrences(of: "setVertexBuffer(", in: renderer), 2)
        XCTAssertEqual(occurrences(of: "setFragmentBuffer(", in: renderer), 1)
        XCTAssertTrue(renderer.contains("setVertexBuffer(source.vertices, offset: 0, index: 0)"))
        XCTAssertTrue(renderer.contains("setVertexBuffer(uniforms, offset: uniformOffset, index: 1)"))
        XCTAssertTrue(renderer.contains("setFragmentBuffer(uniforms, offset: uniformOffset, index: 1)"))
    }

    func testRendererNamesTheSameThreeFunctions() throws {
        let entryPoints = try shaderDeclarations()
            .filter { $0.isFunction && ($0.keyword == "vertex" || $0.keyword == "fragment") }.map(\.name)
        let named = Flight3DTestSupport.stringLiterals(in: try text(Self.rendererPath)).map(\.text)
            .filter { $0.hasPrefix("flight3d") }
        XCTAssertEqual(named.sorted(), entryPoints.sorted(),
                       "the renderer looks the shader's functions up by name: the two lists must be the same")
        XCTAssertEqual(named.count, 3)
    }

    // MARK: - single sources

    func testSampleCountHasOneSource() throws {
        let metalView = try code(Self.metalViewPath)
        let renderer = try code(Self.rendererPath)
        XCTAssertEqual(assignments(to: "sampleCount", in: metalView), ["Flight3DLimits.rasterSampleCount"],
                       "the view takes its sample count from the one constant, once")
        XCTAssertEqual(assignments(to: "rasterSampleCount", in: renderer), ["view.sampleCount"],
                       "every pipeline takes its sample count from the view it draws into")
        XCTAssertTrue(renderer.contains("rasterSampleCount = view.sampleCount"))
        XCTAssertEqual(assignments(to: "sampleCount", in: renderer), [], "the renderer never sets a sample count itself")
        XCTAssertEqual(assignments(to: "rasterSampleCount", in: metalView), [])
        XCTAssertFalse(renderer.contains("Flight3DLimits.rasterSampleCount"),
                       "the renderer reads the view, so the pipelines cannot disagree with their target")
    }

    func testSlotIsTakenAndReleasedInDraw() throws {
        let renderer = try code(Self.rendererPath)
        let draw = try XCTUnwrap(body(ofFunction: "func draw(in view: MTKView)", in: renderer),
                                 "Flight3DRenderer has no draw(in:)")
        XCTAssertEqual(occurrences(of: "slots.wait(", in: renderer), 1, "a frame slot is taken in one place")
        XCTAssertEqual(occurrences(of: "slots.wait(", in: draw), 1, "and that place is draw(in:)")
        XCTAssertTrue(draw.contains("slots.wait(timeout: .now())"), "taking a slot never blocks the main thread")
        // Released twice in the text: on the early return with no drawable, and by the completion handler.
        XCTAssertEqual(occurrences(of: "slots.signal()", in: draw), 2)
        XCTAssertEqual(occurrences(of: "slots.signal()", in: renderer), 2, "a slot is released only by draw(in:)")
        XCTAssertTrue(draw.contains("addCompletedHandler { @Sendable [slots] _ in slots.signal() }"),
                      "the handler keeps the semaphore alive, touches nothing else and is not main-actor code")
        XCTAssertFalse(renderer.contains("tryAcquireSlot"))
        XCTAssertFalse(try code(Self.metalViewPath).contains("tryAcquireSlot"))
    }

    /// Risk R2: whether a triangle faces the eye is decided in one place, so that it can be flipped in one.
    func testFrontFacingHasOnePlace() throws {
        let renderer = try code(Self.rendererPath)
        XCTAssertEqual(occurrences(of: "MTLWinding.", in: renderer), 1)
        XCTAssertTrue(renderer.contains("static let frontFacing = MTLWinding.counterClockwise"))
        XCTAssertEqual(occurrences(of: "setFrontFacing(", in: renderer), 1)
        XCTAssertTrue(renderer.contains("setFrontFacing(Self.frontFacing)"))
    }

    /// The renderer uses no simd (the frame is plain floats) and neither file reaches past its two frameworks.
    func testPlatformFilesImportOnlyWhatTheyNeed() throws {
        let imports: (String) -> [String] = { source in
            source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("import ") }
        }
        XCTAssertEqual(imports(try code(Self.rendererPath)), ["import MetalKit"])
        XCTAssertEqual(imports(try code(Self.metalViewPath)), ["import MetalKit", "import SwiftUI"])
    }
}
