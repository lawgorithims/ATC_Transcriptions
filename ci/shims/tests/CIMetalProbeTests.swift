import Metal
import XCTest

/// CI ONLY. The workflow copies this file into the unit-test target for the length of one job; it is
/// not one of the app's tests and is never part of the app.
///
/// It says what Metal the simulator on the build machine offers: the device, the shader functions in
/// the app's own compiled library, and whether a triangle drawn off screen comes back in the colour
/// it was given. Each fact is one line starting with `CI-METAL`, printed and also written to the
/// file named by the environment variable CI_PROBE_OUT, because a test's standard output does not
/// always reach the build log.
///
/// It never fails. A simulator without Metal is something to report, not a broken build.
final class CIMetalProbeTests: XCTestCase {

    private struct ProbeFailure: Error, CustomStringConvertible {
        let description: String
    }

    func testMetalInThisSimulator() {
        var facts: [String] = []
        defer { Self.emit(facts) }

        guard let device = MTLCreateSystemDefaultDevice() else {
            facts.append("device=nil (MTLCreateSystemDefaultDevice returned nothing)")
            return
        }
        facts.append("device=\(device.name)")

        let families: [(MTLGPUFamily, String)] = [
            (.apple1, "apple1"), (.apple2, "apple2"), (.apple3, "apple3"), (.apple4, "apple4"),
            (.apple5, "apple5"), (.apple6, "apple6"), (.apple7, "apple7"), (.apple8, "apple8"),
        ]
        let supported = families.filter { device.supportsFamily($0.0) }.map { $0.1 }
        facts.append("gpu-families=\(supported.isEmpty ? "none" : supported.joined(separator: ","))")

        // The tests are hosted by the app, so the main bundle is the app and this is its default.metallib.
        do {
            let library = try device.makeDefaultLibrary(bundle: Bundle.main)
            facts.append("app-shader-functions=\(library.functionNames.sorted().joined(separator: ","))")
        } catch {
            facts.append("app-shader-library=unavailable (\(error.localizedDescription))")
        }

        do {
            let pixel = try Self.drawOnePixel(on: device)
            let expected: [UInt8] = [255, 128, 0, 255]
            let close = zip(pixel, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
            facts.append("offscreen-draw=\(close ? "ok" : "WRONG-COLOUR") rgba=\(pixel) expected=\(expected)")
        } catch {
            facts.append("offscreen-draw=failed (\(error))")
        }
    }

    /// Compiles a two-function shader at run time, fills a 4×4 target with one colour, and reads a pixel back.
    private static func drawOnePixel(on device: MTLDevice) throws -> [UInt8] {
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct CIProbeVertex { float4 position [[position]]; };

        vertex CIProbeVertex ci_probe_vertex(uint vid [[vertex_id]]) {
            float2 corners[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            CIProbeVertex out;
            out.position = float4(corners[vid], 0.0, 1.0);
            return out;
        }

        fragment float4 ci_probe_fragment() {
            return float4(1.0, 0.5, 0.0, 1.0);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        guard let vertex = library.makeFunction(name: "ci_probe_vertex"),
              let fragment = library.makeFunction(name: "ci_probe_fragment") else {
            throw ProbeFailure(description: "the probe's shader functions are missing from its library")
        }
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = vertex
        pipelineDescriptor.fragmentFunction = fragment
        pipelineDescriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)

        let side = 4
        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: false)
        textureDescriptor.usage = [.renderTarget]
        textureDescriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: textureDescriptor),
              let readback = device.makeBuffer(length: side * side * 4, options: .storageModeShared),
              let queue = device.makeCommandQueue(),
              let commands = queue.makeCommandBuffer() else {
            throw ProbeFailure(description: "no texture, buffer, queue or command buffer")
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let render = commands.makeRenderCommandEncoder(descriptor: pass) else {
            throw ProbeFailure(description: "no render encoder")
        }
        render.setRenderPipelineState(pipeline)
        render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        render.endEncoding()

        guard let blit = commands.makeBlitCommandEncoder() else {
            throw ProbeFailure(description: "no blit encoder")
        }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: side, height: side, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: side * 4, destinationBytesPerImage: side * side * 4)
        blit.endEncoding()

        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }

        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        return [bytes[0], bytes[1], bytes[2], bytes[3]]
    }

    private static func emit(_ facts: [String]) {
        let text = facts.map { "CI-METAL " + $0 }.joined(separator: "\n") + "\n"
        print(text, terminator: "")
        let path = ProcessInfo.processInfo.environment["CI_PROBE_OUT"] ?? "/tmp/ci-metal-probe.txt"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
