// Build-time Metal shaders for the direct-frame editor renderer
// (architecture §6.1). Compiled into the app's default MTLLibrary by
// Xcode; there is no runtime `makeLibrary(source:)` path.
//
// One pipeline draws both solid quads (rects and carets) and
// atlas-textured glyph coverage quads. Positions arrive in pixels with
// a top-left origin (y down) and are converted to Metal NDC here.
#include <metal_stdlib>
using namespace metal;

struct MetalEditorRendererVertexIn {
    float x;
    float y;
    float r;
    float g;
    float b;
    float a;
    float u;
    float v;
    float textured;
};

struct MetalEditorRendererVertexOut {
    float4 position [[position]];
    float4 color;
    float2 uv;
    float textured;
};

struct MetalEditorRendererUniformsIn {
    float viewportWidth;
    float viewportHeight;
};

vertex MetalEditorRendererVertexOut metalEditorVertex(
    uint vertexID [[vertex_id]],
    constant MetalEditorRendererVertexIn *vertices [[buffer(0)]],
    constant MetalEditorRendererUniformsIn &uniforms [[buffer(1)]]
) {
    MetalEditorRendererVertexIn in = vertices[vertexID];
    MetalEditorRendererVertexOut out;
    float ndcX = 2.0 * in.x / uniforms.viewportWidth - 1.0;
    float ndcY = 1.0 - 2.0 * in.y / uniforms.viewportHeight;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.color = float4(in.r, in.g, in.b, in.a);
    out.uv = float2(in.u, in.v);
    out.textured = in.textured;
    return out;
}

fragment float4 metalEditorFragment(
    MetalEditorRendererVertexOut in [[stage_in]],
    texture2d<float> atlas [[texture(0)]],
    sampler atlasSampler [[sampler(0)]]
) {
    float coverage = mix(1.0, atlas.sample(atlasSampler, in.uv).r, in.textured);
    return float4(in.color.rgb, in.color.a * coverage);
}
