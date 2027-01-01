#if canImport(Metal)
import MetalKit
import XCTest
@testable import ATCTranscribe

/// The renderer drawn for real: frames made by hand, encoded into an offscreen target with the view's own
/// formats and sample count, and read back.
///
/// Everything else about the Flight 3D picture is tested without a GPU, because the renderer decides
/// nothing: the core composes a frame, and a software rasteriser draws the same frame for the picture
/// tests. What is left to go wrong is what these tests cover, and none of it shows up as a compile error:
/// that the shader compiled and its three functions were found; that Metal agrees with the core about
/// which way a triangle faces (an airspace volume shows its far walls only); that a clip-space batch
/// reads the second uniform block, at its offset, on every frame slot; that a frame composed for another
/// scene is cleared rather than drawn; and that the GPU's picture is the software rasteriser's picture,
/// which is what gives every other picture test its meaning.
///
/// Mac-only: the file compiles to nothing where there is no Metal, and each test skips on a machine with
/// no Metal device. With a device, a view that cannot be made is a FAILURE, not a skip: it means the shader
/// library or a pipeline did not build.
@MainActor
final class Flight3DRendererTests: XCTestCase {

    private typealias Fixture = Flight3DRendererFixture

    /// The view under test, the renderer it owns, and a command queue of the test's own on the same device.
    private struct Rig {
        let view: Flight3DMetalView
        let renderer: Flight3DRenderer
        let device: MTLDevice
        let queue: MTLCommandQueue
    }

    // MARK: - rig

    private func makeRig() throws -> Rig {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device on this machine") }
        let made = Flight3DMetalView.make(frame: CGRect(x: 0, y: 0, width: 128, height: 128))
        let view = try XCTUnwrap(made, "a Metal device exists, but the shader library or a pipeline did not build")
        let device = try XCTUnwrap(view.device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        return Rig(view: view, renderer: view.renderer, device: device, queue: queue)
    }

    /// A static scene around the two meshes. The terrain surface is a flat stand-in: the renderer reads
    /// only the epoch and the meshes.
    private func makeScene(epoch: Int = Flight3DRendererFixture.epoch, terrain: Flight3DMesh = .empty,
                           airspace: Flight3DMesh = .empty) -> Flight3DStaticScene {
        let plan = Flight3DTestSupport.plan(centre: Flight3DTestSupport.rainier)
        let window = Flight3DTestSupport.syntheticWindow(plan: plan) { _, _ in 0 }
        let surface = Flight3DTerrainBuilder.surface(window: window, plan: plan)
        var fills = Flight3DAirspaceResult.empty
        fills.mesh = airspace
        return Flight3DStaticScene(epoch: epoch, signature: 0, frame: surface.frame, surface: surface, terrain: terrain,
                                   airspace: fills, route: [], sceneTopM: 6_000, palette: Flight3DPalette.make(.day))
    }

    /// An offscreen pass like the view's: colour and depth in the view's formats and sample count, resolved
    /// into a single-sample texture. Private storage throughout, which every Metal target supports; the
    /// pixels come back through a blit into a shared buffer.
    private func makePass(_ rig: Rig) throws -> (pass: MTLRenderPassDescriptor, resolved: MTLTexture) {
        let side = Fixture.sidePx
        let samples = Flight3DLimits.rasterSampleCount
        let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: rig.view.colorPixelFormat, width: side,
                                                             height: side, mipmapped: false)
        color.usage = .renderTarget
        color.storageMode = .private
        let resolved = try XCTUnwrap(rig.device.makeTexture(descriptor: color))
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: rig.view.depthStencilPixelFormat, width: side,
                                                             height: side, mipmapped: false)
        depth.usage = .renderTarget
        depth.storageMode = .private
        let pass = MTLRenderPassDescriptor()
        if samples > 1 {
            color.textureType = .type2DMultisample
            color.sampleCount = samples
            depth.textureType = .type2DMultisample
            depth.sampleCount = samples
            pass.colorAttachments[0].texture = try XCTUnwrap(rig.device.makeTexture(descriptor: color))
            pass.colorAttachments[0].resolveTexture = resolved
            pass.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            pass.colorAttachments[0].texture = resolved
            pass.colorAttachments[0].storeAction = .store
        }
        pass.depthAttachment.texture = try XCTUnwrap(rig.device.makeTexture(descriptor: depth))
        pass.depthAttachment.storeAction = .dontCare
        return (pass, resolved)
    }

    /// Draws `frame` into a fresh offscreen target by the rule `draw(in:)` applies (encode it if it belongs
    /// to the uploaded scene, clear otherwise) and reads the resolved picture back.
    private func render(_ frame: Flight3DFrame?, with rig: Rig, slot: Int = 0,
                        file: StaticString = #filePath, line: UInt = #line) throws -> Flight3DRenderedPicture {
        let side = Fixture.sidePx
        let byteCount = side * side * 4
        let target = try makePass(rig)
        let command = try XCTUnwrap(rig.queue.makeCommandBuffer(), file: file, line: line)
        rig.renderer.encodeOrClear(frame, pass: target.pass, into: command, slot: slot)
        let readback = try XCTUnwrap(rig.device.makeBuffer(length: byteCount, options: .storageModeShared), file: file, line: line)
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder(), file: file, line: line)
        blit.copy(from: target.resolved, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: side, height: side, depth: 1), to: readback, destinationOffset: 0,
                  destinationBytesPerRow: side * 4, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertTrue(command.status == .completed, "the command buffer did not complete", file: file, line: line)
        XCTAssertNil(command.error, file: file, line: line)
        let bytes = [UInt8](UnsafeRawBufferPointer(start: readback.contents(), count: byteCount))
        return Flight3DRenderedPicture(side: side, bytes: bytes)
    }

    private func assertColor(_ got: Flight3DColor, _ want: Flight3DColor,
                             accuracy: Float = Flight3DRendererFixture.exactTolerance,
                             _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.r, want.r, accuracy: accuracy, "\(what): red", file: file, line: line)
        XCTAssertEqual(got.g, want.g, accuracy: accuracy, "\(what): green", file: file, line: line)
        XCTAssertEqual(got.b, want.b, accuracy: accuracy, "\(what): blue", file: file, line: line)
    }

    // MARK: - tests

    func testPipelinesBuild() throws {
        let rig = try makeRig()
        XCTAssertTrue(rig.renderer.buildPipelines(for: rig.view), "the three pipelines build for the view's formats")
        XCTAssertEqual(rig.view.sampleCount, Flight3DLimits.rasterSampleCount)
        XCTAssertTrue(rig.view.colorPixelFormat == .bgra8Unorm)
        XCTAssertTrue(rig.view.depthStencilPixelFormat == .depth32Float)
        XCTAssertTrue(rig.view.isPaused, "the view draws only when the controller calls draw()")
        XCTAssertFalse(rig.view.enableSetNeedsDisplay)
        XCTAssertTrue(rig.view.isHidden, "hidden until the controller has something to show")
        XCTAssertTrue(rig.view.delegate === rig.renderer)
        XCTAssertNil(rig.renderer.uploadedEpoch, "nothing is uploaded before the first scene")
    }

    /// A scene with no airspace, or with no terrain at all, is normal: nothing to allocate is not a failure.
    func testUploadRecordsTheEpochAndAcceptsEmptyMeshes() throws {
        let rig = try makeRig()
        XCTAssertTrue(rig.renderer.upload(makeScene(epoch: 3)))
        XCTAssertEqual(rig.renderer.uploadedEpoch, 3)
        XCTAssertTrue(rig.renderer.upload(makeScene(epoch: 4, terrain: Fixture.comparisonTerrain())))
        XCTAssertEqual(rig.renderer.uploadedEpoch, 4)
    }

    func testOffscreenFrameMatchesSoftRasterAtProbes() throws {
        let rig = try makeRig()
        let scene = makeScene(terrain: Fixture.comparisonTerrain(), airspace: Fixture.comparisonAirspace())
        XCTAssertTrue(rig.renderer.upload(scene))
        let frame = Fixture.comparisonFrame()
        let picture = try render(frame, with: rig)
        let software = Flight3DSoftRaster(frame: frame, scene: scene)
        XCTAssertEqual(Fixture.comparisonProbes.count, 12)
        for probe in Fixture.comparisonProbes {
            let sample = software.sample(atPx: probe.pixel)
            XCTAssertEqual(sample.fragmentCount, probe.kinds.count, "premise, \(probe.name): what covers the probe")
            for kind in probe.kinds {
                XCTAssertTrue(sample.drew(kind), "premise, \(probe.name): \(kind) covers the probe")
            }
            assertColor(picture.color(at: probe.pixel), sample.color, accuracy: Fixture.softRasterTolerance, probe.name)
        }
        // Two values known without either rasteriser: untouched sky, and a half-transparent ribbon over it.
        assertColor(picture.color(at: Fixture.skyPixel), frame.clearColor, "sky")
        assertColor(picture.color(at: Fixture.ribbonOverSkyPixel), Fixture.ribbonOverSky, "ribbon over sky")
        // The caution band is hatched: half a hatch period apart, the two pixels must not look alike.
        let hatch = Fixture.cautionHatchPixels
        XCTAssertGreaterThan(Flight3DSoftRaster.maxDifference(picture.color(at: hatch.gap), picture.color(at: hatch.stroke)),
                             0.1, "the caution band is drawn hatched")
    }

    /// Risk R2. The airspace batches cull FRONT faces so that a volume shows its far walls only. If Metal
    /// and the core disagreed about which winding is the front, the near wall would be drawn instead.
    func testFrontFaceCullKeepsFarWall() throws {
        let rig = try makeRig()
        let viewProjection = Fixture.boxViewProjection
        XCTAssertGreaterThan(Fixture.signedAreaNDC(Array(Fixture.boxNearWall.prefix(3)), through: viewProjection), 0,
                             "premise: the near wall is counter-clockwise on screen, which the core calls the front")
        XCTAssertLessThan(Fixture.signedAreaNDC(Array(Fixture.boxFarWall.prefix(3)), through: viewProjection), 0,
                          "premise: the far wall is seen from behind")
        XCTAssertTrue(rig.renderer.upload(makeScene(airspace: Fixture.boxWalls())))
        let picture = try render(Fixture.boxFrame(), with: rig)
        let bothWalls = try XCTUnwrap(Fixture.pixel(of: Fixture.boxBothWallsPoint, through: viewProjection))
        let nearWallOnly = try XCTUnwrap(Fixture.pixel(of: Fixture.boxNearOnlyPoint, through: viewProjection))
        assertColor(picture.color(at: bothWalls), Fixture.blue, "where both walls lie, only the far one is drawn")
        assertColor(picture.color(at: nearWallOnly), Fixture.grey, "where only the near wall lies, nothing is drawn")
        XCTAssertTrue(Flight3DRenderer.frontFacing == .counterClockwise)
    }

    /// A clip-space batch must be drawn with block 1 (identity, no haze, no ring fade). Block 0 of this
    /// frame is sabotaged, so that using it would move the rectangle off screen, paint it the haze colour
    /// and fade it to nothing.
    func testClipSpaceBatchUsesIdentityBlock() throws {
        let rig = try makeRig()
        XCTAssertTrue(rig.renderer.upload(makeScene()))
        let picture = try render(Fixture.identityBlockFrame(), with: rig)
        assertColor(picture.color(at: Fixture.pixel(ndcX: 0, ndcY: 0.5)), Fixture.green,
                    "the rectangle is where its clip coordinates put it, in its own colour: +y is up")
        assertColor(picture.color(at: Fixture.pixel(ndcX: 0, ndcY: -0.5)), Fixture.grey, "nothing below the centre line")
        assertColor(picture.color(at: Fixture.pixel(ndcX: 0.8, ndcY: 0.5)), Fixture.grey, "nothing beside it")
    }

    /// A frozen picture that looks live is the worst failure this view has, and a frame drawn over the
    /// buffers of another scene would be worse than frozen. Both are answered with a cleared picture.
    func testEpochMismatchPresentsClear() throws {
        let rig = try makeRig()
        let sky = Flight3DColor(r: 0.2, g: 0.4, b: 0.6, a: 1)
        var frame = Fixture.coveredFrame(epoch: Fixture.epoch + 1, clear: sky)
        let probes = [Fixture.pixel(ndcX: 0, ndcY: 0), Fixture.pixel(ndcX: -0.9, ndcY: 0.9), Fixture.pixel(ndcX: 0.9, ndcY: -0.9)]

        let beforeAnyUpload = try render(frame, with: rig)
        for probe in probes { assertColor(beforeAnyUpload.color(at: probe), sky, "no scene uploaded yet: cleared") }

        XCTAssertTrue(rig.renderer.upload(makeScene()))
        let stale = try render(frame, with: rig)
        for probe in probes { assertColor(stale.color(at: probe), sky, "a frame of another epoch: cleared to its own sky") }

        let none = try render(nil, with: rig)
        for probe in probes { assertColor(none.color(at: probe), Fixture.black, "no frame at all: black") }

        frame.epoch = Fixture.epoch
        let current = try render(frame, with: rig)
        for probe in probes { assertColor(current.color(at: probe), Fixture.red, "control: the matching epoch is drawn") }
    }

    /// Risk R13. The clip block is bound 256 bytes into the uniform buffer. Every frame slot must accept
    /// that offset and read the right block through it: the left half is drawn through block 0, whose
    /// matrix moves the rectangle there, and the right half through block 1, which leaves it alone.
    func testUniformBufferOffsetsAccepted() throws {
        let rig = try makeRig()
        XCTAssertTrue(rig.renderer.upload(makeScene()))
        let frame = Fixture.twoBlockFrame()
        for slot in 0 ..< Flight3DRenderer.slotCount {
            let picture = try render(frame, with: rig, slot: slot)
            assertColor(picture.color(at: Fixture.pixel(ndcX: -0.5, ndcY: 0)), Fixture.blue, "slot \(slot): block 0 at offset 0")
            assertColor(picture.color(at: Fixture.pixel(ndcX: 0.5, ndcY: 0)), Fixture.green, "slot \(slot): block 1 at offset 256")
        }
    }

    /// A view with no size is normal: SwiftUI makes the view before it lays it out. A draw then asks for
    /// no frame and presents nothing, however often it comes, and so tells the controller nothing was
    /// drawn: the frame stays due.
    func testDrawWithoutSizeTouchesNothing() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device on this machine") }
        let made = Flight3DMetalView.make(frame: .zero)
        let view = try XCTUnwrap(made, "a Metal device exists, but the shader library or a pipeline did not build")
        try XCTSkipUnless(view.drawableSize.width < 1 || view.drawableSize.height < 1, "this view was given a drawable size")
        var asked = 0
        var presented = 0
        view.renderer.pendingFrame = {
            asked += 1
            return nil
        }
        view.renderer.onPresented = { presented += 1 }
        for _ in 0 ..< Flight3DRenderer.slotCount * 2 { view.renderer.draw(in: view) }
        XCTAssertEqual(asked, 0, "a draw with no size must not ask for a frame")
        XCTAssertEqual(presented, 0, "a draw with no size presents nothing")
    }
}

/// The resolved colour attachment: BGRA bytes, row 0 at the top.
private struct Flight3DRenderedPicture {
    let side: Int
    let bytes: [UInt8]

    /// A pixel outside the picture reads as NaN, which fails every comparison.
    func color(at pixel: (x: Int, y: Int)) -> Flight3DColor {
        let offset = (pixel.y * side + pixel.x) * 4
        guard pixel.x >= 0, pixel.y >= 0, pixel.x < side, pixel.y < side, offset + 3 < bytes.count else {
            return Flight3DColor(r: .nan, g: .nan, b: .nan, a: .nan)
        }
        return Flight3DColor(r: Float(bytes[offset + 2]) / 255, g: Float(bytes[offset + 1]) / 255,
                             b: Float(bytes[offset]) / 255, a: Float(bytes[offset + 3]) / 255)
    }
}

/// Frames, meshes and probe pixels made by hand. Nothing here touches Metal: every value can be drawn by
/// the renderer and by the software rasteriser alike, and every expectation the tests above hold the GPU
/// to is one the software rasteriser meets for the same frame.
private enum Flight3DRendererFixture {

    typealias Pixel = (x: Int, y: Int)

    /// The offscreen target is square: 256 pixels a side.
    static let sidePx = 256
    /// The epoch every fixture scene and frame carries unless a test says otherwise.
    static let epoch = 7

    /// For a colour known exactly. One 8-bit step is 0.004; resolving four equal samples and a blend or
    /// two stay well inside this.
    static let exactTolerance: Float = 0.02
    /// For a colour the software rasteriser computed. It takes one sample a pixel, does not round to 8
    /// bits and differences `fwidth` forward instead of inside a 2 x 2 block; away from triangle edges all
    /// of that is far below this.
    static let softRasterTolerance: Float = 0.04

    static let grey = Flight3DColor(r: 0.5, g: 0.5, b: 0.5, a: 1)
    static let red = Flight3DColor(r: 1, g: 0, b: 0, a: 1)
    static let green = Flight3DColor(r: 0, g: 1, b: 0, a: 1)
    static let blue = Flight3DColor(r: 0, g: 0, b: 1, a: 1)
    static let black = Flight3DColor(r: 0, g: 0, b: 0, a: 1)

    // MARK: geometry

    /// Two triangles, (a, b, c) and (a, c, d), with one colour per corner and one `aux` for all four.
    static func appendQuad(_ corners: [F3Vec3], colors: [Flight3DColor], aux: Float = 0, to mesh: inout Flight3DMesh) {
        assert(corners.count == 4 && colors.count == 4, "a quad has four corners")
        guard corners.count == 4, colors.count == 4 else { return }
        let first = UInt32(mesh.vertexCount)
        for (p, c) in zip(corners, colors) {
            mesh.vertices += [Float(p.x), Float(p.y), Float(p.z), c.r, c.g, c.b, c.a, aux]
        }
        mesh.indices += [first, first + 1, first + 2, first, first + 2, first + 3]
    }

    static func appendQuad(_ corners: [F3Vec3], color: Flight3DColor, to mesh: inout Flight3DMesh) {
        appendQuad(corners, colors: [color, color, color, color], to: &mesh)
    }

    /// A rectangle in normalised device coordinates, counter-clockwise with y up, at depth 0.5.
    static func clipRectangle(x0: Double, x1: Double, y0: Double, y1: Double) -> [F3Vec3] {
        [F3Vec3(x: x0, y: y0, z: 0.5), F3Vec3(x: x1, y: y0, z: 0.5), F3Vec3(x: x1, y: y1, z: 0.5),
         F3Vec3(x: x0, y: y1, z: 0.5)]
    }

    /// The pixel that holds a point given in normalised device coordinates. Row 0 is the TOP of the
    /// picture: +y in clip space is up on screen.
    static func pixel(ndcX: Double, ndcY: Double) -> Pixel {
        let side = Double(sidePx)
        let x = Int(((ndcX + 1) / 2 * side).rounded(.down))
        let y = Int(((1 - ndcY) / 2 * side).rounded(.down))
        return (min(max(x, 0), sidePx - 1), min(max(y, 0), sidePx - 1))
    }

    /// Where a world point lands, or nil behind the eye.
    static func pixel(of world: F3Vec3, through viewProjection: F3Mat4) -> Pixel? {
        let clip = viewProjection.transform(world)
        guard clip.w > 1e-6 else { return nil }
        return pixel(ndcX: clip.x / clip.w, ndcY: clip.y / clip.w)
    }

    // MARK: frames

    static func put(_ values: [Float], at slot: Int, block: Int, into frame: inout Flight3DFrame) {
        let start = block * Flight3DLimits.uniformBlockFloats + slot
        assert(start >= 0 && start + values.count <= frame.uniforms.count, "a uniform slot outside the frame's blocks")
        guard start >= 0, start + values.count <= frame.uniforms.count else { return }
        frame.uniforms.replaceSubrange(start ..< start + values.count, with: values)
    }

    /// A frame whose two uniform blocks add nothing to a fragment: no haze, no ring fade, no contour, no
    /// grid, no awareness. What comes out of either fragment function is the vertex colour. Block 0 carries
    /// `viewProjection`, block 1 the identity, as the engine writes them.
    ///
    /// ⚠️ The contour gate is given its real, positive threshold: `smoothstep` between two equal edges is
    /// undefined in the shader.
    static func plainFrame(epoch: Int = Flight3DRendererFixture.epoch, clear: Flight3DColor = grey,
                           viewProjection: F3Mat4 = .identity) -> Flight3DFrame {
        var frame = Flight3DFrame()
        frame.epoch = epoch
        frame.widthPx = sidePx
        frame.heightPx = sidePx
        frame.clearColor = clear
        frame.viewProjection = viewProjection
        for block in 0 ..< Flight3DLimits.uniformBlockCount {
            let base = block * Flight3DLimits.uniformBlockFloats
            (block == 0 ? viewProjection : F3Mat4.identity)
                .write(into: &frame.uniforms, at: base + Flight3DUniformSlot.viewProjection)
            put([0, 0, 1, 0], at: Flight3DUniformSlot.fade, block: block, into: &frame)
            put([1e30, 2e30, 1, 0], at: Flight3DUniformSlot.ring, block: block, into: &frame)
            put([1, 1, 0, 0], at: Flight3DUniformSlot.grid, block: block, into: &frame)
            put([0, 0, 0, Float(Flight3DLimits.contourGateLo)], at: Flight3DUniformSlot.gridColor, block: block, into: &frame)
        }
        return frame
    }

    /// Replaces the frame's dynamic geometry with `mesh` and draws all of it as one batch.
    static func setDynamic(_ mesh: Flight3DMesh, as batch: Flight3DBatch, in frame: inout Flight3DFrame) {
        frame.dynamicVertices = mesh.vertices
        frame.dynamicIndices = mesh.indices
        var whole = batch
        whole.source = .dynamic
        whole.indexStart = 0
        whole.indexCount = mesh.indices.count
        frame.batches = [whole]
    }

    /// The state the engine gives each kind of batch, with an empty index range.
    static func batch(_ kind: Flight3DBatchKind) -> Flight3DBatch {
        func make(_ source: Flight3DMeshSource, _ shader: Flight3DShader, _ blend: Flight3DBlend, test: Bool,
                  write: Bool, _ cull: Flight3DCull, _ space: Flight3DSpace) -> Flight3DBatch {
            Flight3DBatch(kind: kind, source: source, shader: shader, blend: blend, depthTest: test, depthWrite: write,
                          cull: cull, space: space, indexStart: 0, indexCount: 0)
        }
        switch kind {
        case .terrain: return make(.terrain, .terrain, .opaque, test: true, write: true, .none, .world)
        case .trafficSolid, .ownshipSolid: return make(.dynamic, .solid, .opaque, test: true, write: true, .none, .world)
        case .airspaceVolume: return make(.airspace, .solid, .alpha, test: true, write: false, .front, .world)
        case .ghosts: return make(.dynamic, .solid, .alpha, test: false, write: false, .none, .world)
        case .ribbonsTested: return make(.dynamic, .solid, .alpha, test: true, write: false, .none, .clip)
        case .ribbonsOnTop: return make(.dynamic, .solid, .alpha, test: false, write: false, .none, .clip)
        }
    }

    /// A full-screen red rectangle in clip space over `clear`: every pixel tells a drawn frame from a
    /// cleared one.
    static func coveredFrame(epoch: Int, clear: Flight3DColor) -> Flight3DFrame {
        var frame = plainFrame(epoch: epoch, clear: clear)
        var cover = Flight3DMesh.empty
        appendQuad(clipRectangle(x0: -1, x1: 1, y0: -1, y1: 1), color: red, to: &cover)
        setDynamic(cover, as: batch(.ribbonsOnTop), in: &frame)
        return frame
    }

    /// A green rectangle in clip space, above the centre line, in a frame whose block 0 would ruin it: a
    /// matrix that moves everything off screen to the right, haze at full strength in magenta, and a ring
    /// fade that is complete one metre from a far-away centre.
    static func identityBlockFrame() -> Flight3DFrame {
        var offScreen = F3Mat4.identity
        offScreen.c3r0 = 10
        var frame = plainFrame(viewProjection: offScreen)
        put([1_000, 1_000, 1, 1], at: Flight3DUniformSlot.fade, block: 0, into: &frame)
        put([0, 1, 1, 0], at: Flight3DUniformSlot.ring, block: 0, into: &frame)
        put([1, 0, 1, 8], at: Flight3DUniformSlot.hazeColor, block: 0, into: &frame)
        var rectangle = Flight3DMesh.empty
        appendQuad(clipRectangle(x0: -0.5, x1: 0.5, y0: 0.25, y1: 0.75), color: green, to: &rectangle)
        setDynamic(rectangle, as: batch(.ribbonsOnTop), in: &frame)
        return frame
    }

    /// The same rectangle, the right half of the screen, twice: blue as a world batch, which block 0's
    /// matrix moves onto the left half, and green as a clip batch, which block 1 leaves where it is. Read
    /// either batch through the other's block and a half comes out empty or in the wrong colour.
    static func twoBlockFrame() -> Flight3DFrame {
        var shiftLeft = F3Mat4.identity
        shiftLeft.c3r0 = -1
        var frame = plainFrame(viewProjection: shiftLeft)
        var mesh = Flight3DMesh.empty
        appendQuad(clipRectangle(x0: 0, x1: 1, y0: -1, y1: 1), color: blue, to: &mesh)
        appendQuad(clipRectangle(x0: 0, x1: 1, y0: -1, y1: 1), color: green, to: &mesh)
        frame.dynamicVertices = mesh.vertices
        frame.dynamicIndices = mesh.indices
        var world = batch(.ghosts)
        world.indexCount = 6
        var clip = batch(.ribbonsOnTop)
        clip.indexStart = 6
        clip.indexCount = 6
        frame.batches = [world, clip]
        return frame
    }

    // MARK: the two-wall box

    /// An eye 1 km south of the origin, looking north and level, through the core's own matrices.
    static let boxViewProjection = Flight3DProjection.perspective(fovYDeg: 60, aspect: 1, nearM: 10, farM: 5_000)
        * Flight3DProjection.view(eye: F3Vec3(x: 0, y: -1_000, z: 0), yawDeg: 0, pitchDownDeg: 0)

    /// The south wall of a box about the origin, the one NEAREST that eye, wound as the airspace builder
    /// winds every wall: counter-clockwise seen from outside the box.
    static let boxNearWall = [F3Vec3(x: -200, y: -100, z: -200), F3Vec3(x: 200, y: -100, z: -200),
                              F3Vec3(x: 200, y: -100, z: 200), F3Vec3(x: -200, y: -100, z: 200)]
    /// The north wall, the FAR one. Seen from outside the box (from the north) it is counter-clockwise too.
    static let boxFarWall = [F3Vec3(x: 200, y: 100, z: -200), F3Vec3(x: -200, y: 100, z: -200),
                             F3Vec3(x: -200, y: 100, z: 200), F3Vec3(x: 200, y: 100, z: 200)]
    /// On the far wall and, seen from the eye, behind the near one. Off both walls' diagonals, so the
    /// pixel lies inside one triangle of each.
    static let boxBothWallsPoint = F3Vec3(x: 40, y: 100, z: 90)
    /// On the near wall, but outside the far wall's smaller outline on screen.
    static let boxNearOnlyPoint = F3Vec3(x: 182, y: -100, z: 0)

    /// The near wall red, the far wall blue, both opaque so that either one drawn is unmistakable.
    static func boxWalls() -> Flight3DMesh {
        var walls = Flight3DMesh.empty
        appendQuad(boxNearWall, color: red, to: &walls)
        appendQuad(boxFarWall, color: blue, to: &walls)
        return walls
    }

    /// Both walls as one airspace batch, in the state the engine gives a volume's fill.
    static func boxFrame() -> Flight3DFrame {
        var frame = plainFrame(viewProjection: boxViewProjection)
        var walls = batch(.airspaceVolume)
        walls.indexCount = boxWalls().indices.count
        frame.batches = [walls]
        return frame
    }

    /// Twice the signed area of a triangle in normalised device coordinates, y up: positive = counter-clockwise.
    static func signedAreaNDC(_ triangle: [F3Vec3], through viewProjection: F3Mat4) -> Double {
        let p = triangle.map { viewProjection.transform($0) }.map { (x: $0.x / $0.w, y: $0.y / $0.w) }
        guard p.count == 3 else { return 0 }
        return (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x)
    }

    // MARK: the comparison scene

    /// An eye south of and above a sloping field, looking north and 20 degrees down.
    static let comparisonViewProjection = Flight3DProjection.perspective(fovYDeg: 50, aspect: 1, nearM: 10, farM: 20_000)
        * Flight3DProjection.view(eye: F3Vec3(x: 0, y: -1_500, z: 600), yawDeg: 0, pitchDownDeg: 20)

    /// The height of the comparison field under a point: 0 m at its south edge, 400 m at its north edge.
    static func comparisonGround(x: Double, y: Double) -> F3Vec3 {
        F3Vec3(x: x, y: y, z: (y + 1_200) * 400 / 3_800)
    }

    /// Three bands of ground rising to the north. Their raw cell heights (`aux`) are below the caution
    /// threshold, between the two thresholds, and above the warning one, from south to north.
    static func comparisonTerrain() -> Flight3DMesh {
        var mesh = Flight3DMesh.empty
        let bands: [(south: Double, north: Double, rawM: Float)] = [(-1_200, 0, 100), (0, 1_200, 300), (1_200, 2_600, 500)]
        for band in bands {
            let corners = [comparisonGround(x: -2_500, y: band.south), comparisonGround(x: 2_500, y: band.south),
                           comparisonGround(x: 2_500, y: band.north), comparisonGround(x: -2_500, y: band.north)]
            let tints = corners.map { Flight3DColor(r: 0.30 + Float($0.z) / 1_600, g: 0.45 + Float($0.z) / 8_000, b: 0.25, a: 1) }
            appendQuad(corners, colors: tints, aux: band.rawM, to: &mesh)
        }
        return mesh
    }

    /// Two walls across the field, each wound outward as a volume's walls are. The eye is south of both, so
    /// the southern one faces it and is culled, and the northern one is the far wall that is kept.
    static func comparisonAirspace() -> Flight3DMesh {
        var mesh = Flight3DMesh.empty
        appendQuad([F3Vec3(x: -600, y: 900, z: 100), F3Vec3(x: 600, y: 900, z: 100),
                    F3Vec3(x: 600, y: 900, z: 900), F3Vec3(x: -600, y: 900, z: 900)],
                   color: Flight3DColor(r: 0.9, g: 0.2, b: 0.2, a: 0.3), to: &mesh)
        appendQuad([F3Vec3(x: 600, y: 1_500, z: 200), F3Vec3(x: -600, y: 1_500, z: 200),
                    F3Vec3(x: -600, y: 1_500, z: 1_000), F3Vec3(x: 600, y: 1_500, z: 1_000)],
                   color: Flight3DColor(r: 0.2, g: 0.4, b: 0.9, a: 0.3), to: &mesh)
        return mesh
    }

    /// One frame that uses every pipeline, every depth state, both uniform blocks and all three mesh
    /// sources: terrain with awareness, contours, grid, haze and the ring fade switched on; an opaque solid
    /// above it; the two translucent walls; and a translucent rectangle in clip space over the sky.
    static func comparisonFrame() -> Flight3DFrame {
        let sky = Flight3DColor(r: 0.62, g: 0.72, b: 0.82, a: 1)
        var frame = plainFrame(clear: sky, viewProjection: comparisonViewProjection)
        put([0, 0, 4_000, 0.85], at: Flight3DUniformSlot.fade, block: 0, into: &frame)
        put([2_000, 2_800, 50, 0.35], at: Flight3DUniformSlot.ring, block: 0, into: &frame)
        put([250, 250, 0.16, 0.6], at: Flight3DUniformSlot.grid, block: 0, into: &frame)
        put([250, 450, 1, 0.7], at: Flight3DUniformSlot.aware, block: 0, into: &frame)
        put([sky.r, sky.g, sky.b, 8], at: Flight3DUniformSlot.hazeColor, block: 0, into: &frame)
        put([0.1, 0.1, 0.1, Float(Flight3DLimits.contourGateLo)], at: Flight3DUniformSlot.gridColor, block: 0, into: &frame)
        put([0.95, 0.75, 0.10, 0.35], at: Flight3DUniformSlot.cautionColor, block: 0, into: &frame)
        put([0.85, 0.15, 0.10, 0], at: Flight3DUniformSlot.warningColor, block: 0, into: &frame)

        var dynamic = Flight3DMesh.empty
        let hull = Flight3DColor(r: 0.90, g: 0.90, b: 0.95, a: 1)
        appendQuad([F3Vec3(x: -150, y: 300, z: 350), F3Vec3(x: 150, y: 300, z: 350),
                    F3Vec3(x: 150, y: 700, z: 410), F3Vec3(x: -150, y: 700, z: 410)], color: hull, to: &dynamic)
        appendQuad(clipRectangle(x0: -0.9, x1: -0.5, y0: 0.55, y1: 0.9),
                   color: Flight3DColor(r: 1.0, g: 0.8, b: 0.0, a: 0.5), to: &dynamic)
        frame.dynamicVertices = dynamic.vertices
        frame.dynamicIndices = dynamic.indices

        var terrain = batch(.terrain)
        terrain.indexCount = comparisonTerrain().indices.count
        var solid = batch(.ownshipSolid)
        solid.indexCount = 6
        var walls = batch(.airspaceVolume)
        walls.indexCount = comparisonAirspace().indices.count
        var ribbon = batch(.ribbonsOnTop)
        ribbon.indexStart = 6
        ribbon.indexCount = 6
        frame.batches = [terrain, solid, walls, ribbon]
        return frame
    }

    // MARK: probes

    /// A pixel of the comparison frame and what the frame puts there.
    struct Probe {
        let name: String
        let pixel: Pixel
        /// Every kind of batch that leaves a fragment on the pixel. Empty = untouched sky.
        let kinds: [Flight3DBatchKind]
    }

    static let skyPixel: Pixel = (230, 12)
    static let ribbonOverSkyPixel: Pixel = (38, 32)
    /// The comparison frame's ribbon, half transparent, over its sky.
    static let ribbonOverSky = Flight3DColor(r: 0.81, g: 0.76, b: 0.41, a: 1)
    /// Two pixels of the caution band on one row, half a hatch period apart and each in the middle of its
    /// phase: with a period of 8 px, (x + 0.5 + y + 0.5) / 8 has the fraction 0.25 at the first, 0.75 at the second.
    static let cautionHatchPixels: (gap: Pixel, stroke: Pixel) = ((55, 98), (59, 98))

    /// Twelve pixels of the comparison frame, each at least two pixels inside whatever covers it: the
    /// software rasteriser takes one sample a pixel and the GPU four, so the two differ along triangle
    /// edges and nowhere else. Between them they pass through both fragment functions, all three depth
    /// states, both blends, the front-face cull and both uniform blocks.
    static let comparisonProbes: [Probe] = [
        Probe(name: "ground below the caution height", pixel: (54, 150), kinds: [.terrain]),
        Probe(name: "ground on a drawn line", pixel: (77, 136), kinds: [.terrain]),
        Probe(name: "caution band, between strokes", pixel: cautionHatchPixels.gap, kinds: [.terrain]),
        Probe(name: "caution band, on a stroke", pixel: cautionHatchPixels.stroke, kinds: [.terrain]),
        Probe(name: "warning band", pixel: (222, 54), kinds: [.terrain]),
        Probe(name: "ground fading out at the ring", pixel: (225, 50), kinds: [.terrain]),
        Probe(name: "opaque solid above the ground", pixel: (128, 60), kinds: [.terrain, .ownshipSolid]),
        Probe(name: "far wall over ground", pixel: (165, 53), kinds: [.terrain, .airspaceVolume]),
        Probe(name: "far wall over sky", pixel: (167, 6), kinds: [.airspaceVolume]),
        Probe(name: "near wall, culled, over ground", pixel: (194, 53), kinds: [.terrain]),
        Probe(name: "ribbon over sky", pixel: ribbonOverSkyPixel, kinds: [.ribbonsOnTop]),
        Probe(name: "sky", pixel: skyPixel, kinds: []),
    ]
}
#endif
