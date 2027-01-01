import MetalKit

/// Moves one composed Flight 3D frame to the GPU, and nothing more.
///
/// **It decides nothing about the picture.** The pure core (`Core/Flight3D`) composes a `Flight3DFrame`: which
/// batches, in which order, with which depth, blend and cull state, and every vertex and uniform as plain
/// floats. This class copies those floats into Metal buffers and issues one indexed draw per batch with the
/// state the batch names. The test rasteriser draws the very same description in software, so the picture is
/// checked without a GPU and this file only has to be a faithful courier. If an `if` about WHAT to draw is
/// ever wanted here, it belongs in the core, with a test.
///
/// **Static and dynamic geometry.** Terrain and airspace fills are uploaded once per scene epoch (`upload`)
/// and drawn from there every frame, in world space, through the frame's one view-projection matrix. The
/// aircraft, the traffic and every line are rebuilt by the core each frame and copied into one of
/// `slotCount` preallocated buffer sets, used round-robin, so a frame the GPU is still reading is never
/// overwritten and nothing is allocated while drawing.
///
/// **A frame that cannot be drawn is cleared, never left.** Metal keeps showing the last presented drawable
/// for as long as nothing newer is presented, and a frozen picture that looks live is the worst failure
/// this view has. So once a drawable has been taken, `draw(in:)` always presents: the composed frame when
/// it belongs to the uploaded scene, otherwise a cleared one. The cases where it presents nothing at all
/// (no size, no free slot, no drawable) are counted by the controller, which keeps the frame due, and a
/// watchdog outside this class covers a picture that stops.
///
/// Threading: everything runs on the main thread except the command buffer's completion handler, which
/// Metal calls on a thread of its own and which only signals the slot semaphore.
final class Flight3DRenderer: NSObject, MTKViewDelegate {

    /// Frames that may be in flight at once, and so the number of dynamic buffer sets.
    static let slotCount = 3

    /// Which winding is the FRONT of a triangle. The core winds counter-clockwise in normalised device
    /// coordinates with y up, and airspace walls are wound so that their outside is the front.
    ///
    /// ⚠️ This is the ONE place the convention crosses into Metal. The airspace batches cull front faces
    /// so that only the far walls of a volume are drawn; with the wrong value here the near walls are
    /// drawn instead, and nothing fails to compile. `Flight3DRendererTests.testFrontFaceCullKeepsFarWall`
    /// pins it.
    static let frontFacing = MTLWinding.counterClockwise

    /// The entry points in `Flight3DShaders.metal`. `Flight3DShaderContractTests` checks that the file
    /// defines exactly these.
    static let vertexFunctionName = "flight3dVertex"
    static let terrainFragmentName = "flight3dTerrainFragment"
    static let solidFragmentName = "flight3dSolidFragment"

    /// The frame to draw, asked for once per `draw(in:)`. Set by the controller; nil draws a cleared picture.
    ///
    /// Typed `@MainActor` because the controller assigns a main-actor closure. It is only ever called
    /// inside the `MainActor.assumeIsolated` block of `draw(in:)`.
    var pendingFrame: (@MainActor () -> Flight3DFrame?)?

    /// Called once for every frame that was PRESENTED, on the main thread, before `draw(in:)` returns.
    /// A draw that presented nothing does not call it, which is how the controller knows the frame is
    /// still due.
    var onPresented: (@MainActor () -> Void)?

    /// The epoch of the static scene whose buffers are held. A frame composed for any other epoch would
    /// index into the wrong meshes, so it is not drawn.
    private(set) var uploadedEpoch: Int?

    /// One mesh on the GPU. A batch's index range is checked against `indexCount` before it is drawn.
    private struct MeshBuffers {
        let vertices: MTLBuffer
        let indices: MTLBuffer
        let indexCount: Int
    }

    /// The buffers one frame in flight owns: its dynamic geometry and its two uniform blocks.
    private struct FrameSlot {
        let vertices: MTLBuffer
        let indices: MTLBuffer
        let uniforms: MTLBuffer
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let vertexFunction: MTLFunction
    private let terrainFragment: MTLFunction
    private let solidFragment: MTLFunction
    private let depthTestedWrite: MTLDepthStencilState
    private let depthTested: MTLDepthStencilState
    private let depthUntested: MTLDepthStencilState
    private let frameSlots: [FrameSlot]
    private let slots = DispatchSemaphore(value: Flight3DRenderer.slotCount)
    private var frameIndex = 0
    private var terrainPipeline: MTLRenderPipelineState?
    private var solidOpaquePipeline: MTLRenderPipelineState?
    private var solidAlphaPipeline: MTLRenderPipelineState?
    private var terrainMesh: MeshBuffers?
    private var airspaceMesh: MeshBuffers?

    // MARK: - setup

    /// nil when anything the renderer cannot work without is missing: the device, a command queue, the
    /// app's shader library or one of the three functions in it, a depth state, or a dynamic buffer. The
    /// caller then reports that the 3D view cannot start; nothing here traps.
    ///
    /// It reads nothing from a view. The pipelines, which depend on the view's pixel formats and sample
    /// count, are built by `buildPipelines(for:)` once the view has been configured.
    init?(device: MTLDevice?) {
        assert(Thread.isMainThread, "Flight3DRenderer is made on the main thread")
        guard let device, let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: Flight3DRenderer.vertexFunctionName),
              let terrain = library.makeFunction(name: Flight3DRenderer.terrainFragmentName),
              let solid = library.makeFunction(name: Flight3DRenderer.solidFragmentName),
              let testedWrite = Flight3DRenderer.depthState(device, compare: .lessEqual, write: true),
              let tested = Flight3DRenderer.depthState(device, compare: .lessEqual, write: false),
              let untested = Flight3DRenderer.depthState(device, compare: .always, write: false),
              let frameSlots = Flight3DRenderer.makeFrameSlots(device) else { return nil }
        assert(frameSlots.count == Flight3DRenderer.slotCount, "one buffer set per frame in flight")
        self.device = device
        self.queue = queue
        vertexFunction = vertex
        terrainFragment = terrain
        solidFragment = solid
        depthTestedWrite = testedWrite
        depthTested = tested
        depthUntested = untested
        self.frameSlots = frameSlots
        super.init()
    }

    private static func depthState(_ device: MTLDevice, compare: MTLCompareFunction,
                                   write: Bool) -> MTLDepthStencilState? {
        let descriptor = MTLDepthStencilDescriptor()
        descriptor.depthCompareFunction = compare
        descriptor.isDepthWriteEnabled = write
        return device.makeDepthStencilState(descriptor: descriptor)
    }

    /// All `slotCount` buffer sets at their caps, or nil when any allocation fails. They are the only
    /// dynamic buffers the renderer ever makes: a frame is copied into them, never into new memory.
    private static func makeFrameSlots(_ device: MTLDevice) -> [FrameSlot]? {
        let vertexBytes = Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexBytes
        let indexBytes = Flight3DLimits.maxDynamicIndices * MemoryLayout<UInt32>.stride
        let uniformBytes = Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats
            * MemoryLayout<Float>.stride
        assert(vertexBytes > 0 && indexBytes > 0 && uniformBytes > 0, "a dynamic cap is zero")
        assert(Flight3DLimits.vertexBytes == Flight3DLimits.vertexFloats * MemoryLayout<Float>.stride,
               "the vertex layout is eight floats")
        var made: [FrameSlot] = []
        made.reserveCapacity(slotCount)
        for _ in 0 ..< slotCount {
            guard let vertices = device.makeBuffer(length: vertexBytes, options: .storageModeShared),
                  let indices = device.makeBuffer(length: indexBytes, options: .storageModeShared),
                  let uniforms = device.makeBuffer(length: uniformBytes, options: .storageModeShared) else {
                return nil
            }
            made.append(FrameSlot(vertices: vertices, indices: indices, uniforms: uniforms))
        }
        return made
    }

    /// Builds the three pipeline states for `view`. Called once by `Flight3DMetalView.make`, AFTER the view
    /// has been configured, because a pipeline must agree with the pixel formats and the sample count of
    /// the target it draws into and the view is the one source of those. False when any of the three
    /// cannot be made, or when the device cannot draw with the view's sample count; the caller then has
    /// no renderer.
    func buildPipelines(for view: MTKView) -> Bool {
        assert(Thread.isMainThread, "Flight3DRenderer.buildPipelines must run on the main thread")
        assert(device.supportsTextureSampleCount(view.sampleCount), "the device cannot draw with the view's sample count")
        guard device.supportsTextureSampleCount(view.sampleCount) else { return false }
        terrainPipeline = pipeline(fragment: terrainFragment, blended: false, view: view)
        // "Opaque" for a solid batch means only that it writes depth. The solid stage's alpha falls below one
        // inside the ring fade, and with blending off that premultiplied output would be stored as it is: the
        // far aircraft would go dark instead of thinning out. Blended, alpha 1 still stores the colour unchanged.
        solidOpaquePipeline = pipeline(fragment: solidFragment, blended: true, view: view)
        solidAlphaPipeline = pipeline(fragment: solidFragment, blended: true, view: view)
        return terrainPipeline != nil && solidOpaquePipeline != nil && solidAlphaPipeline != nil
    }

    /// One pipeline. There is no vertex descriptor: the vertex function indexes the raw buffer by vertex id.
    /// The blended form expects PREMULTIPLIED colour from the fragment stage, so the source factor is one.
    ///
    /// nil for a view whose formats are not set yet: Metal's validation may stop the app on a pipeline
    /// with no target format, where a nil here only means the 3D view cannot start.
    private func pipeline(fragment: MTLFunction, blended: Bool, view: MTKView) -> MTLRenderPipelineState? {
        assert(view.colorPixelFormat != .invalid, "the view has no colour format yet")
        assert(view.depthStencilPixelFormat != .invalid, "the view has no depth format yet: every pass is drawn against one")
        guard view.colorPixelFormat != .invalid, view.depthStencilPixelFormat != .invalid else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragment
        descriptor.rasterSampleCount = view.sampleCount
        descriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        guard let attachment = descriptor.colorAttachments[0] else { return nil }
        attachment.pixelFormat = view.colorPixelFormat
        attachment.isBlendingEnabled = blended
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    // MARK: - static scene

    /// Copies the terrain and airspace meshes of `scene` to the GPU and records its epoch. Main thread,
    /// outside `draw(in:)`.
    ///
    /// False when an allocation failed. The buffers and the epoch held before are then kept whole, so
    /// frames of the previous scene still draw: the new set replaces the old only when all of it was made.
    /// An empty mesh is not a failure (a scene with no airspace, or with no terrain data, is normal); its
    /// batches are simply skipped.
    ///
    /// Replacing the buffers while a frame is in flight is safe: a command buffer retains what it draws from.
    func upload(_ scene: Flight3DStaticScene) -> Bool {
        assert(Thread.isMainThread, "Flight3DRenderer.upload must run on the main thread")
        assert(scene.terrain.vertexCount <= Flight3DLimits.maxTerrainVertices
               && scene.airspace.mesh.vertexCount <= Flight3DLimits.maxAirspaceVertices,
               "a static mesh is over its cap")
        let terrain = meshBuffers(scene.terrain)
        let airspace = meshBuffers(scene.airspace.mesh)
        guard !terrain.failed, !airspace.failed else { return false }
        terrainMesh = terrain.buffers
        airspaceMesh = airspace.buffers
        uploadedEpoch = scene.epoch
        return true
    }

    /// The GPU copy of `mesh`. An empty mesh gives no buffers and is not a failure: a buffer of length
    /// zero cannot be made, so it must not be asked for.
    private func meshBuffers(_ mesh: Flight3DMesh) -> (buffers: MeshBuffers?, failed: Bool) {
        assert(mesh.vertices.count % Flight3DLimits.vertexFloats == 0, "a static mesh holds whole vertices")
        assert(mesh.indices.allSatisfy { Int($0) < mesh.vertexCount }, "a static index names no vertex")
        guard !mesh.vertices.isEmpty, !mesh.indices.isEmpty else { return (nil, false) }
        guard let vertices = makeBuffer(mesh.vertices), let indices = makeBuffer(mesh.indices) else {
            return (nil, true)
        }
        return (MeshBuffers(vertices: vertices, indices: indices, indexCount: mesh.indices.count), false)
    }

    /// Only ever called with `[Float]` and `[UInt32]`, whose storage is the bytes the shader reads.
    private func makeBuffer<Element>(_ values: [Element]) -> MTLBuffer? {
        values.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress, raw.count > 0 else { return nil }
            return device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
        }
    }

    // MARK: - MTKViewDelegate

    /// Empty on purpose. `Flight3DMetalView.layoutSubviews` reports the size, in points and with the scale
    /// the pixel budget chose, straight to the controller; nothing here depends on the drawable's size.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// One frame. Called by the controller's own `view.draw()` on the main thread (the view is always
    /// paused), and occasionally by UIKit on its own, for a snapshot.
    ///
    /// The frame slot is taken AND released here, by this one function, so a draw that nobody counted can
    /// never signal the semaphore more often than it waited on it.
    ///
    /// Three early returns present nothing and touch nothing, and all three are normal: a view with no
    /// size yet, three frames still in flight, and no drawable. From the moment a drawable is held the
    /// function always presents, because returning without presenting would leave the previous frame on
    /// screen looking live.
    ///
    /// ⚠️ The completion handler runs on Metal's thread. It captures the semaphore and nothing else: the
    /// capture keeps the semaphore alive until every frame in flight has signalled (releasing one below
    /// its starting value traps), and naming `self` there would reach main-thread state from that thread.
    /// It is marked `@Sendable` because it is written inside main-actor code: without the mark a closure
    /// takes on the isolation of the place it is written in, which this one must not have.
    ///
    /// ⚠️ `MainActor.assumeIsolated`, not a `Task` hop: the hooks are main-actor closures, the call is
    /// already on the main thread, and a hop would present the frame one turn late.
    func draw(in view: MTKView) {
        assert(Thread.isMainThread, "Flight3DRenderer.draw must run on the main thread")
        MainActor.assumeIsolated {
            assert(frameIndex >= 0 && frameIndex < Self.slotCount, "the frame slot index left its range")
            guard view.drawableSize.width >= 1, view.drawableSize.height >= 1 else { return }
            guard slots.wait(timeout: .now()) == .success else { return }
            guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
                  let command = queue.makeCommandBuffer() else {
                slots.signal()
                return
            }
            command.addCompletedHandler { @Sendable [slots] _ in slots.signal() }
            let slot = frameIndex
            frameIndex = (frameIndex + 1) % Self.slotCount
            encodeOrClear(pendingFrame?(), pass: pass, into: command, slot: slot)
            command.present(drawable)
            command.commit()
            onPresented?()
        }
    }

    // MARK: - encoding

    /// Fills `pass` with `frame` when it can be drawn, and with a cleared picture when it cannot: no frame
    /// at all (black), or a frame composed for a scene other than the uploaded one (its own sky colour).
    /// Never the old picture. Depth clears to 1, the far plane, whatever the pass was set to.
    ///
    /// Separate from `draw(in:)` so that the rule can be rendered into an offscreen target and read back;
    /// a drawable's pixels cannot be.
    func encodeOrClear(_ frame: Flight3DFrame?, pass: MTLRenderPassDescriptor, into command: MTLCommandBuffer,
                       slot: Int) {
        let clear = frame?.clearColor ?? Flight3DColor(r: 0, g: 0, b: 0, a: 1)
        assert(clear.r >= 0 && clear.r <= 1 && clear.g >= 0 && clear.g <= 1 && clear.b >= 0 && clear.b <= 1,
               "the clear colour is display-encoded 0...1")
        assert(slot >= 0 && slot < frameSlots.count, "no such frame slot")
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(clear.r), green: Double(clear.g),
                                                            blue: Double(clear.b), alpha: 1)
        pass.colorAttachments[0].loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.loadAction = .clear
        if let frame, frame.epoch == uploadedEpoch, slot >= 0, slot < frameSlots.count {
            encode(frame, pass: pass, into: command, slot: slot)
        } else {
            command.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        }
    }

    /// Copies the frame's dynamic geometry and uniforms into the slot's buffers and draws its batches in
    /// order, each with exactly the state it names. No allocation: byte counts are clamped to the buffers,
    /// which were sized from the same caps the core composes within.
    ///
    /// A batch is skipped, never trapped on, when it is empty, when its source mesh is not on the GPU, or
    /// when its index range passes the end of that source. The core never composes such a batch; the
    /// check is what keeps a mistake there from reading outside a buffer.
    func encode(_ frame: Flight3DFrame, pass: MTLRenderPassDescriptor, into command: MTLCommandBuffer, slot: Int) {
        assert(frame.uniforms.count == Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats,
               "a frame carries both uniform blocks")
        assert(frame.batches.count <= Flight3DLimits.maxBatches, "more batches than the cap")
        guard slot >= 0, slot < frameSlots.count else { return }
        let buffers = frameSlots[slot]
        Self.copy(frame.dynamicVertices, into: buffers.vertices)
        let dynamicIndexBytes = Self.copy(frame.dynamicIndices, into: buffers.indices)
        Self.copy(frame.uniforms, into: buffers.uniforms)
        let dynamic = MeshBuffers(vertices: buffers.vertices, indices: buffers.indices,
                                  indexCount: dynamicIndexBytes / MemoryLayout<UInt32>.stride)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setFrontFacing(Self.frontFacing)
        for batch in frame.batches.prefix(Flight3DLimits.maxBatches) {
            drawBatch(batch, dynamic: dynamic, uniforms: buffers.uniforms, with: encoder)
        }
        encoder.endEncoding()
    }

    private func drawBatch(_ batch: Flight3DBatch, dynamic: MeshBuffers, uniforms: MTLBuffer,
                           with encoder: MTLRenderCommandEncoder) {
        assert(batch.indexStart >= 0 && batch.indexCount >= 0, "a batch's index range is negative")
        assert(batch.indexCount % 3 == 0, "a batch draws whole triangles")
        guard let source = mesh(batch.source, dynamic: dynamic), let pipeline = pipelineState(for: batch),
              batch.indexCount > 0, batch.indexStart >= 0, batch.indexStart <= source.indexCount,
              batch.indexCount <= source.indexCount - batch.indexStart else { return }
        let blockBytes = Flight3DLimits.uniformBlockFloats * MemoryLayout<Float>.stride
        let uniformOffset = batch.space == .world ? 0 : blockBytes
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState(for: batch))
        encoder.setCullMode(Self.cullMode(batch.cull))
        encoder.setVertexBuffer(source.vertices, offset: 0, index: 0)
        encoder.setVertexBuffer(uniforms, offset: uniformOffset, index: 1)
        encoder.setFragmentBuffer(uniforms, offset: uniformOffset, index: 1)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: batch.indexCount, indexType: .uint32,
                                      indexBuffer: source.indices,
                                      indexBufferOffset: batch.indexStart * MemoryLayout<UInt32>.stride)
    }

    private func mesh(_ source: Flight3DMeshSource, dynamic: MeshBuffers) -> MeshBuffers? {
        switch source {
        case .terrain: return terrainMesh
        case .airspace: return airspaceMesh
        case .dynamic: return dynamic
        }
    }

    /// The terrain stage is always opaque: its fragment function returns alpha 1 whatever the batch says.
    private func pipelineState(for batch: Flight3DBatch) -> MTLRenderPipelineState? {
        switch batch.shader {
        case .terrain: return terrainPipeline
        case .solid: return batch.blend == .alpha ? solidAlphaPipeline : solidOpaquePipeline
        }
    }

    /// Three states cover every batch the core composes. A batch that does not test depth does not write
    /// it either: the ghost and on-top passes must not hide what is drawn after them.
    private func depthState(for batch: Flight3DBatch) -> MTLDepthStencilState {
        guard batch.depthTest else { return depthUntested }
        return batch.depthWrite ? depthTestedWrite : depthTested
    }

    private static func cullMode(_ cull: Flight3DCull) -> MTLCullMode {
        switch cull {
        case .none: return MTLCullMode.none
        case .back: return MTLCullMode.back
        case .front: return MTLCullMode.front
        }
    }

    /// Copies as much of `values` as the buffer holds and answers the number of bytes copied. Only ever
    /// called with `[Float]` and `[UInt32]`; the buffer lengths are whole multiples of both strides.
    @discardableResult
    private static func copy<Element>(_ values: [Element], into buffer: MTLBuffer) -> Int {
        assert(buffer.length % MemoryLayout<Element>.stride == 0, "a buffer holds whole elements")
        assert(values.count * MemoryLayout<Element>.stride <= buffer.length, "a frame array is over its cap")
        return values.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            let byteCount = min(raw.count, buffer.length)
            buffer.contents().copyMemory(from: base, byteCount: byteCount)
            return byteCount
        }
    }
}
