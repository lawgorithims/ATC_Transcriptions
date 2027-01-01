#include <metal_stdlib>
using namespace metal;

// Shaders for the Flight 3D view: one vertex stage and two fragment stages, three pipelines in all
// (terrain, solid opaque, solid blended).
//
// The shader decides nothing about WHAT is drawn. The pure core composes every frame as plain floats
// (Core/Flight3D/Flight3DFrame.swift): vertices in world metres or, for the line ribbons, already in
// clip space; and two uniform blocks, of which a batch binds one. Block 0 holds the frame's
// view-projection, block 1 an identity matrix with the haze and the ring fade switched off, so the
// same two fragment functions serve both spaces without a branch.
//
// The terrain stage does the three things that need one answer per pixel rather than per vertex: the
// awareness colouring of a whole RAW cell (`aux`, flat, compared with two thresholds the core
// computed), contour and grid lines of constant pixel width, and the fade to the sky colour.
//
// The test rasteriser (ATCTranscribeTests/Flight3DSoftRaster.swift) evaluates the same formulas in
// Swift, which is how a picture is checked without a GPU. A change to a formula here is a change
// there, and in Flight3DFade for the two fade terms.
//
// Colour: display-encoded values written unchanged to a bgra8Unorm target; straight alpha in the
// vertices, premultiplied only at the output of the solid stage.
//
// The two structs below are layouts shared with Swift by OFFSET, not by name: no Swift struct
// mirrors them, the core writes floats at Flight3DUniformSlot offsets. Moving a field here without
// moving its slot draws nonsense with no compile error; Flight3DShaderContractTests pins the pair.

// One vertex = 32 bytes, alignment 4: x y z | r g b a | aux. Flight3DLimits.vertexFloats = 8.
struct Flight3DVertexIn {
    packed_float3 position;
    packed_float4 color;
    float aux;
};

// One block = 256 bytes = 64 floats. Field order and float offsets are Flight3DUniformSlot.
struct Flight3DUniforms {
    float4x4 viewProjection;   //  0
    float4 fade;               // 16  centreX, centreY, hazeDistanceM, hazeMax
    float4 ring;               // 20  ringStartM, ringEndM, contourIntervalM, contourStrength
    float4 grid;               // 24  spacingEastM, spacingNorthM, gridStrength, lineHalfWidthPx
    float4 aware;              // 28  cautionAtOrAboveM, warningAtOrAboveM, on, mix
    float4 hazeColor;          // 32  r, g, b, hatchPeriodPx
    float4 gridColor;          // 36  r, g, b, contourGateLo
    float4 cautionColor;       // 40  r, g, b, hatchLow
    float4 warningColor;       // 44  r, g, b, 0
    float4 spare[4];           // 48
};

struct Flight3DVaryings {
    float4 position [[position]];
    float4 color;
    float3 world;
    float aux [[flat]];
};

vertex Flight3DVaryings flight3dVertex(uint vid [[vertex_id]],
                                       const device Flight3DVertexIn *vertices [[buffer(0)]],
                                       constant Flight3DUniforms &u [[buffer(1)]]) {
    Flight3DVertexIn v = vertices[vid];
    float3 p = float3(v.position);
    Flight3DVaryings o;
    o.position = u.viewProjection * float4(p, 1.0);
    o.color = float4(v.color);
    o.world = p;
    o.aux = v.aux;
    return o;
}

static float flight3dRing(float2 xy, constant Flight3DUniforms &u) {
    return smoothstep(u.ring.x, u.ring.y, distance(xy, u.fade.xy));
}

static float flight3dHaze(float2 xy, constant Flight3DUniforms &u) {
    float q = distance(xy, u.fade.xy) / max(u.fade.z, 1.0);
    return min(1.0 - exp(-q * q), u.fade.w);
}

// Coverage of a line at every integer value of c, constant width in pixels, fading out before it aliases.
static float flight3dLine(float c, float w, float halfWidthPx) {
    float px = abs(fract(c - 0.5) - 0.5) / max(w, 1e-9);
    float cov = 1.0 - smoothstep(halfWidthPx - 0.5, halfWidthPx + 0.5, px);
    return cov * (1.0 - smoothstep(0.25, 0.5, w));
}

fragment float4 flight3dTerrainFragment(Flight3DVaryings in [[stage_in]],
                                        constant Flight3DUniforms &u [[buffer(1)]]) {
    float3 rgb = in.color.rgb;
    float c = in.world.z / max(u.ring.z, 1.0);
    float gxc = in.world.x / max(u.grid.x, 1.0);
    float gyc = in.world.y / max(u.grid.y, 1.0);
    float cw = fwidth(c);
    float gxw = fwidth(gxc);
    float gyw = fwidth(gyc);
    if (u.aware.z > 0.5) {
        float stroke = step(0.5, fract((in.position.x + in.position.y) / max(u.hazeColor.w, 1.0)));
        if (in.aux >= u.aware.y) {
            rgb = mix(rgb, u.warningColor.rgb, u.aware.w);                                   // solid
        } else if (in.aux >= u.aware.x) {
            rgb = mix(rgb, u.cautionColor.rgb, u.aware.w * mix(u.cautionColor.w, 1.0, stroke)); // hatched
        }
    }
    // Contours: none on flat ground (slope gate) and none at sea level (index 0): open water is 0 m DATA.
    float gate = smoothstep(u.gridColor.w, u.gridColor.w * 10.0, cw) * step(0.5, abs(c));
    rgb *= 1.0 - u.ring.w * gate * flight3dLine(c, cw, u.grid.w);
    float g = max(flight3dLine(gxc, gxw, u.grid.w), flight3dLine(gyc, gyw, u.grid.w));
    rgb = mix(rgb, u.gridColor.rgb, u.grid.z * g);
    float f = max(flight3dHaze(in.world.xy, u), flight3dRing(in.world.xy, u));
    return float4(mix(rgb, u.hazeColor.rgb, f), 1.0);
}

fragment float4 flight3dSolidFragment(Flight3DVaryings in [[stage_in]],
                                      constant Flight3DUniforms &u [[buffer(1)]]) {
    float3 rgb = mix(in.color.rgb, u.hazeColor.rgb, flight3dHaze(in.world.xy, u));
    float a = in.color.a * (1.0 - flight3dRing(in.world.xy, u));
    return float4(rgb * a, a);   // premultiplied
}
