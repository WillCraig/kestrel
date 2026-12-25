// Build-time Metal shaders for the direct-frame editor renderer
// (architecture §6.1). Compiled into the app's default MTLLibrary by
// Xcode; there is no runtime `makeLibrary(source:)` path.
//
// One pipeline draws both solid quads (rects and carets) and
// atlas-textured glyph quads. Positions arrive in pixels with
// a top-left origin (y down) and are converted to Metal NDC here.
// Multi-page atlases are bound as texture2d_array:
//   texture 0: r8Unorm coverage array (alpha glyphs, foreground-tinted)
//   texture 1: rgba8Unorm color array (color/emoji glyphs, drawn as-is)
// `textured` is 0 = solid, 1 = coverage, 2 = color; `layer` is the page
// (array slice) index.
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
    float layer;
};

struct MetalEditorRendererVertexOut {
    float4 position [[position]];
    float4 color;
    float2 uv;
    float textured;
    float layer;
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
    out.layer = in.layer;
    return out;
}

fragment float4 metalEditorFragment(
    MetalEditorRendererVertexOut in [[stage_in]],
    texture2d_array<float> coverageAtlas [[texture(0)]],
    texture2d_array<float> colorAtlas [[texture(1)]],
    sampler atlasSampler [[sampler(0)]]
) {
    if (in.textured < 0.5) {
        return in.color;
    }
    uint layer = uint(in.layer);
    if (in.textured < 1.5) {
        float coverage = coverageAtlas.sample(atlasSampler, in.uv, layer).r;
        return float4(in.color.rgb, in.color.a * coverage);
    }
    // Color/bitmap glyph (emoji): draw its own RGB as-is, with coverage
    // from the glyph alpha and any foreground alpha (selection/opacity).
    // The atlas stores straight RGBA; the pipeline's source-alpha blend
    // applies alpha once.
    float4 sample = colorAtlas.sample(atlasSampler, in.uv, layer);
    return float4(sample.rgb, sample.a * in.color.a);
}
