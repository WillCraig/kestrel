import CoreText
import Foundation
import Metal
import QuartzCore
import os

/// One vertex: position in *pixels* (y down from the top-left, already
/// multiplied by the display scale on the CPU), linear RGBA colour,
/// atlas UV, and `textured` (1 = sample the glyph atlas coverage,
/// 0 = solid colour).
struct MetalEditorVertex {
    var x: Float
    var y: Float
    var r: Float
    var g: Float
    var b: Float
    var a: Float
    var u: Float
    var v: Float
    var textured: Float
}

/// Uniforms for the editor pipeline: the render target size in pixels.
struct MetalEditorUniforms {
    var viewportWidth: Float
    var viewportHeight: Float
}

/// Draws an encoded display-list blob (see `DisplayListCodec`) with
/// Metal: one pipeline for rects/carets (solid) and glyph runs
/// (atlas-textured), built into a reusable vertex buffer so a frame
/// costs no per-glyph allocation.
///
/// Partial redraw: when the frame carries damage rects, the renderer
/// renders into a retained backing texture without clearing, setting
/// a scissor rect per damage region and replaying the frame's
/// vertices (the GPU discards outside the scissor). The backing
/// texture is then blitted to the `CAMetalLayer` drawable. A frame
/// with empty damage (the wire format's full-redraw signal) clears
/// with `clearColor` and draws unclipped.
final class MetalDisplayListRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: GlyphAtlas
    /// Records wire-format walk + vertex build + GPU encode per frame.
    let signposter = OSSignposter(subsystem: "com.willcraig.kestrel", category: "EditorRender")

    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let vertexBuffer: MTLBuffer
    private let vertexCapacity: Int
    private var backingTexture: MTLTexture?

    /// Caret width in points (the wire caret primitive carries no
    /// width; the shell owns that platform choice).
    var caretWidthPoints: CGFloat = 1.4

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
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

    struct VertexOut {
        float4 position [[position]];
        float4 color;
        float2 uv;
        float textured;
    };

    struct Uniforms {
        float viewportWidth;
        float viewportHeight;
    };

    vertex VertexOut editorVertex(uint vertexID [[vertex_id]],
                                  constant VertexIn *vertices [[buffer(0)]],
                                  constant Uniforms &uniforms [[buffer(1)]]) {
        VertexIn in = vertices[vertexID];
        VertexOut out;
        float ndcX = 2.0 * in.x / uniforms.viewportWidth - 1.0;
        float ndcY = 1.0 - 2.0 * in.y / uniforms.viewportHeight;
        out.position = float4(ndcX, ndcY, 0.0, 1.0);
        out.color = float4(in.r, in.g, in.b, in.a);
        out.uv = float2(in.u, in.v);
        out.textured = in.textured;
        return out;
    }

    fragment float4 editorFragment(VertexOut in [[stage_in]],
                                   texture2d<float> atlas [[texture(0)]],
                                   sampler atlasSampler [[sampler(0)]]) {
        float coverage = mix(1.0, atlas.sample(atlasSampler, in.uv).r, in.textured);
        return float4(in.color.rgb, in.color.a * coverage);
    }
    """

    /// Creates the renderer, or nil when Metal / pipeline creation is
    /// unavailable (the view then falls back to `TextEditor`).
    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.atlas = GlyphAtlas(device: device)

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            return nil
        }
        guard let vertexFunction = library.makeFunction(name: "editorVertex"),
              let fragmentFunction = library.makeFunction(name: "editorFragment")
        else { return nil }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let blend = descriptor.colorAttachments[0] else { return nil }
        blend.isBlendingEnabled = true
        blend.rgbBlendOperation = .add
        blend.alphaBlendOperation = .add
        blend.sourceRGBBlendFactor = .sourceAlpha
        blend.destinationRGBBlendFactor = .oneMinusSourceAlpha
        blend.sourceAlphaBlendFactor = .one
        blend.destinationAlphaBlendFactor = .oneMinusSourceAlpha

        let vertexDescriptor = MTLVertexDescriptor()
        let stride = MemoryLayout<MetalEditorVertex>.stride
        func attribute(_ index: Int, offset: Int, format: MTLVertexFormat, bufferIndex: Int = 0) {
            vertexDescriptor.attributes[index].offset = offset
            vertexDescriptor.attributes[index].format = format
            vertexDescriptor.attributes[index].bufferIndex = bufferIndex
        }
        attribute(0, offset: 0, format: .float2)
        attribute(1, offset: 8, format: .float4)
        attribute(2, offset: 24, format: .float2)
        attribute(3, offset: 32, format: .float)
        vertexDescriptor.layouts[0].stride = stride
        vertexDescriptor.layouts[0].stepRate = 1
        vertexDescriptor.layouts[0].stepFunction = .perVertex
        descriptor.vertexDescriptor = vertexDescriptor

        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            return nil
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        // Issue #97: glyph quads are sized 1 texel = 1 device pixel and
        // snapped to the pixel grid (see buildVertices), so nearest
        // sampling reproduces each rasterized texel exactly instead of
        // blending neighbours across a sub-pixel offset.
        samplerDescriptor.minFilter = .nearest
        samplerDescriptor.magFilter = .nearest
        samplerDescriptor.sAddressMode = .clampToZero
        samplerDescriptor.tAddressMode = .clampToZero
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        samplerState = sampler

        // 262k vertices ≈ 8k glyphs + rects per frame — far beyond a
        // viewport. Overflow drops the tail of the frame (logged by
        // the caller through the returned count) rather than trapping.
        vertexCapacity = 262_144
        guard let buffer = device.makeBuffer(
            length: vertexCapacity * stride, options: [.storageModeShared])
        else { return nil }
        vertexBuffer = buffer
    }

    // MARK: - Frame encode

    /// Vertices built for the most recent encode (tests/telemetry).
    private(set) var lastVertexCount = 0

    /// Encodes one frame into `target` on `commandBuffer`.
    ///
    /// - Parameter clearColor: used only on full redraws.
    /// - Returns: true when the blob decoded and at least the vertex
    ///   build ran; false on a malformed blob (nothing drawn).
    @discardableResult
    func encode(
        frameBytes: [UInt8],
        into target: MTLTexture,
        on commandBuffer: MTLCommandBuffer,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        let interval = signposter.beginInterval("FrameEncode")
        defer { signposter.endInterval("FrameEncode", interval) }

        guard var reader = try? DisplayListReader(bytes: frameBytes) else { return false }

        var damageRects: [DisplayListDamageRect] = []
        while let rect = reader.nextDamageRect() {
            damageRects.append(rect)
        }
        let isFullRedraw = damageRects.isEmpty

        let vertexCount = buildVertices(reader: &reader, font: font, scale: max(1, scale))
        lastVertexCount = vertexCount
        guard vertexCount > 0 else { return true }

        let passDescriptor = MTLRenderPassDescriptor()
        guard let attachment = passDescriptor.colorAttachments[0] else { return false }
        attachment.texture = target
        attachment.loadAction = isFullRedraw ? .clear : .load
        attachment.clearColor = clearColor
        attachment.storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return false
        }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        var uniforms = MetalEditorUniforms(
            viewportWidth: Float(target.width), viewportHeight: Float(target.height))
        withUnsafeBytes(of: &uniforms) { bytes in
            if let base = bytes.baseAddress {
                encoder.setVertexBytes(base, length: bytes.count, index: 1)
            }
        }
        if let atlasTexture = atlas.texture {
            encoder.setFragmentTexture(atlasTexture, index: 0)
        }
        encoder.setFragmentSamplerState(samplerState, index: 0)

        if isFullRedraw {
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
        } else {
            for damage in damageRects {
                if let scissor = scissorRect(for: damage, targetSize: target, scale: max(1, scale)) {
                    encoder.setScissorRect(scissor)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
                }
            }
        }
        encoder.endEncoding()
        return true
    }

    /// Renders a frame into an offscreen texture and commits (waiting
    /// for completion). Used by unit tests to read pixels back.
    @discardableResult
    func renderOffscreen(
        frameBytes: [UInt8],
        into target: MTLTexture,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let ok = encode(frameBytes: frameBytes, into: target, on: commandBuffer,
                        font: font, scale: scale, clearColor: clearColor)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return ok
    }

    /// Renders a frame via the retained backing texture and presents
    /// the blit result on `drawable`. This is the live path.
    @discardableResult
    func renderToDrawable(
        frameBytes: [UInt8],
        drawable: CAMetalDrawable,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        let drawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        guard let backing = backingTextureInSize(drawableSize) else { return false }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let ok = encode(frameBytes: frameBytes, into: backing, on: commandBuffer,
                        font: font, scale: scale, clearColor: clearColor)
        guard ok else { return false }
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(from: backing, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: backing.width, height: backing.height, depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    // MARK: - Vertex building

    private func backingTextureInSize(_ size: CGSize) -> MTLTexture? {
        if let backingTexture,
           backingTexture.width == Int(size.width), backingTexture.height == Int(size.height) {
            return backingTexture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: max(1, Int(size.width)),
            height: max(1, Int(size.height)), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        backingTexture = texture
        return texture
    }

    func scissorRect(for damage: DisplayListDamageRect, targetSize: MTLTexture,
                    scale: CGFloat) -> MTLScissorRect? {
        let x = max(0, Int((damage.x * Float(scale)).rounded(.down)))
        let y = max(0, Int((damage.y * Float(scale)).rounded(.down)))
        let width = Int((damage.w * Float(scale)).rounded(.up))
        let height = Int((damage.h * Float(scale)).rounded(.up))
        guard width > 0, height > 0, x < targetSize.width, y < targetSize.height else { return nil }
        return MTLScissorRect(
            x: x, y: y,
            width: min(width, targetSize.width - x),
            height: min(height, targetSize.height - y)
        )
    }

    private func buildVertices(reader: inout DisplayListReader,
                               font: CTFont, scale: CGFloat) -> Int {
        let bufferPointer = vertexBuffer.contents()
            .assumingMemoryBound(to: MetalEditorVertex.self)
        var count = 0

        func appendQuad(x0: Float, y0: Float, x1: Float, y1: Float,
                        color: SIMD4<Float>, u0: Float, v0: Float, u1: Float, v1: Float,
                        textured: Float) {
            guard count + 6 <= vertexCapacity else { return }
            let s = Float(scale)
            let quad: [(Float, Float, Float, Float)] = [
                (x0 * s, y0 * s, u0, v0),
                (x1 * s, y0 * s, u1, v0),
                (x0 * s, y1 * s, u0, v1),
                (x1 * s, y0 * s, u1, v0),
                (x1 * s, y1 * s, u1, v1),
                (x0 * s, y1 * s, u0, v1),
            ]
            for (px, py, u, v) in quad {
                bufferPointer[count] = MetalEditorVertex(
                    x: px, y: py,
                    r: color.x, g: color.y, b: color.z, a: color.w,
                    u: u, v: v, textured: textured)
                count += 1
            }
        }

        while let primitive = reader.nextPrimitive() {
            switch primitive {
            case let .rect(x, y, w, h, rgba):
                guard w > 0, h > 0 else { continue }
                let c = unpack(rgba)
                appendQuad(x0: x, y0: y, x1: x + w, y1: y + h, color: c,
                           u0: 0, v0: 0, u1: 0, v1: 0, textured: 0)

            case let .caret(x, y, h, rgba):
                guard h > 0 else { continue }
                let c = unpack(rgba)
                let width = Float(caretWidthPoints)
                appendQuad(x0: x, y0: y, x1: x + width, y1: y + h, color: c,
                           u0: 0, v0: 0, u1: 0, v1: 0, textured: 0)

            case let .glyphRun(x, y, rgba, glyphOffset, glyphCount):
                let c = unpack(rgba)
                let atlasSize = Float(atlas.textureSize)
                for i in 0..<glyphCount {
                    let glyph = reader.glyph(atGlyphOffset: glyphOffset, index: i)
                    guard glyph.glyphID <= UInt32(UInt16.max),
                          let entry = atlas.entry(glyph: CGGlyph(glyph.glyphID), font: font, scale: scale),
                          !entry.isEmpty
                    else { continue }
                    // Issue #97: one atlas texel must equal exactly one
                    // device pixel. The bitmap is ceil(bounds*scale)
                    // pixels, so sizing the quad from the outline's
                    // point size minifies it (and smears it under linear
                    // sampling). Instead the quad is bitmapPixels/scale
                    // points wide, and its origin — the glyph origin
                    // translated by the glyph's bearing — is snapped to
                    // the device pixel grid, round(point*scale)/scale.
                    // With nearest sampling (above), fragment centres
                    // then land exactly on texel centres: the rasterized
                    // coverage is shown 1:1, unfiltered.
                    let glyphX = x + glyph.dx
                    let glyphY = y + glyph.dy
                    let pixelScale = Float(scale)
                    let destX = ((glyphX + Float(entry.offsetX)) * pixelScale)
                        .rounded() / pixelScale
                    let destTop = ((glyphY - Float(entry.topAboveBaseline)) * pixelScale)
                        .rounded() / pixelScale
                    let destX1 = destX + Float(entry.width) / pixelScale
                    let destY1 = destTop + Float(entry.height) / pixelScale
                    let u0 = Float(entry.x) / atlasSize
                    let v0 = Float(entry.y) / atlasSize
                    let u1 = Float(entry.x + entry.width) / atlasSize
                    let v1 = Float(entry.y + entry.height) / atlasSize
                    appendQuad(x0: destX, y0: destTop, x1: destX1, y1: destY1,
                               color: c, u0: u0, v0: v0, u1: u1, v1: v1, textured: 1)
                }
            }
        }
        return count
    }

    private func unpack(_ rgba: UInt32) -> SIMD4<Float> {
        let c = displayListColorComponents(rgba)
        return SIMD4<Float>(c.r, c.g, c.b, c.a)
    }
}
