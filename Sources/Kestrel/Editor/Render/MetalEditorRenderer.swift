import CoreText
import Foundation
import KestrelRender
import Metal
import QuartzCore
import os

/// One direct-frame vertex: position in *pixels* (top-left origin, y
/// down, already multiplied by the display scale on the CPU), linear
/// RGBA colour, atlas UV, and `textured` (1 = sample glyph coverage,
/// 0 = solid colour).
struct MetalEditorRendererVertex {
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

/// Uniforms for the direct-frame editor pipeline: the render target
/// size in pixels.
struct MetalEditorRendererUniforms {
    var viewportWidth: Float
    var viewportHeight: Float
}

/// Builds vertices directly from `KestrelRender.EncodedFrame` primitives
/// in paint order. Pure with respect to Metal devices: callers supply
/// the preallocated destination buffer and an atlas (which works with a
/// nil device for geometry-only tests).
struct MetalEditorVertexEncoder {
    /// Upper bound on the vertex count needed for `frame`. Every visible
    /// rect/caret contributes six vertices, every glyph contributes six
    /// vertices; glyphs skipped by the atlas simply leave capacity
    /// unused. Used to grow a ring slot before encoding without a
    /// second encoding pass.
    static func requiredVertexCapacity(for frame: EncodedFrame) -> Int {
        var total = 0
        for primitive in frame.primitives {
            switch primitive {
            case .rect(_, _, let w, let h, _):
                if w > 0, h > 0 { total = addingQuads(total) }
            case .caret(_, _, let h, _):
                if h > 0 { total = addingQuads(total) }
            case .glyphRun(_, _, _, let glyphs):
                let (vertices, mulOverflow) = glyphs.count.multipliedReportingOverflow(by: 6)
                if mulOverflow { return Int.max }
                let (sum, overflow) = total.addingReportingOverflow(vertices)
                if overflow { return Int.max }
                total = sum
            }
        }
        return total
    }

    private static func addingQuads(_ total: Int) -> Int {
        let (sum, overflow) = total.addingReportingOverflow(6)
        return overflow ? Int.max : sum
    }

    /// Encodes `frame`'s primitives into `buffer` in frame paint order,
    /// preserving solid/atlas quad ordering, skipping zero-size rects/
    /// carets and path-less glyphs exactly like the legacy KDL1 renderer.
    ///
    /// - Returns: number of vertices written (<= capacity).
    @discardableResult
    static func encode(
        frame: EncodedFrame,
        atlas: MetalEditorGlyphAtlas,
        font: MetalEditorGlyphAtlas.FontHandle,
        scale: Float,
        caretWidthPoints: Float,
        into buffer: UnsafeMutablePointer<MetalEditorRendererVertex>,
        capacity: Int
    ) -> Int {
        var count = 0
        let pixelScale = scale
        let atlasSize = Float(atlas.textureSize)
        let inv255: Float = 1.0 / 255.0

        @inline(__always)
        func writeVertex(
            _ px: Float, _ py: Float,
            _ r: Float, _ g: Float, _ b: Float, _ a: Float,
            _ u: Float, _ v: Float, _ textured: Float
        ) {
            buffer[count] = MetalEditorRendererVertex(
                x: px, y: py,
                r: r, g: g, b: b, a: a,
                u: u, v: v, textured: textured)
            count += 1
        }

        @inline(__always)
        func appendQuad(
            x0: Float, y0: Float, x1: Float, y1: Float,
            r: Float, g: Float, b: Float, a: Float,
            u0: Float, v0: Float, u1: Float, v1: Float,
            textured: Float
        ) {
            guard count + 6 <= capacity else { return }
            let px0 = x0 * pixelScale
            let py0 = y0 * pixelScale
            let px1 = x1 * pixelScale
            let py1 = y1 * pixelScale
            // Same six-vertex order as the legacy renderer:
            // (x0,y0) (x1,y0) (x0,y1) (x1,y0) (x1,y1) (x0,y1).
            writeVertex(px0, py0, r, g, b, a, u0, v0, textured)
            writeVertex(px1, py0, r, g, b, a, u1, v0, textured)
            writeVertex(px0, py1, r, g, b, a, u0, v1, textured)
            writeVertex(px1, py0, r, g, b, a, u1, v0, textured)
            writeVertex(px1, py1, r, g, b, a, u1, v1, textured)
            writeVertex(px0, py1, r, g, b, a, u0, v1, textured)
        }

        for primitive in frame.primitives {
            switch primitive {
            case .rect(let x, let y, let w, let h, let rgba):
                guard w > 0, h > 0 else { continue }
                let r = Float((rgba >> 24) & 0xFF) * inv255
                let g = Float((rgba >> 16) & 0xFF) * inv255
                let b = Float((rgba >> 8) & 0xFF) * inv255
                let a = Float(rgba & 0xFF) * inv255
                appendQuad(
                    x0: x, y0: y, x1: x + w, y1: y + h,
                    r: r, g: g, b: b, a: a,
                    u0: 0, v0: 0, u1: 0, v1: 0, textured: 0)

            case .caret(let x, let y, let h, let rgba):
                guard h > 0 else { continue }
                let r = Float((rgba >> 24) & 0xFF) * inv255
                let g = Float((rgba >> 16) & 0xFF) * inv255
                let b = Float((rgba >> 8) & 0xFF) * inv255
                let a = Float(rgba & 0xFF) * inv255
                appendQuad(
                    x0: x, y0: y, x1: x + caretWidthPoints, y1: y + h,
                    r: r, g: g, b: b, a: a,
                    u0: 0, v0: 0, u1: 0, v1: 0, textured: 0)

            case .glyphRun(let x, let y, let rgba, let glyphs):
                let r = Float((rgba >> 24) & 0xFF) * inv255
                let g = Float((rgba >> 16) & 0xFF) * inv255
                let b = Float((rgba >> 8) & 0xFF) * inv255
                let a = Float(rgba & 0xFF) * inv255
                for glyph in glyphs {
                    guard glyph.glyphID <= UInt32(UInt16.max) else { continue }
                    guard
                        let entry = atlas.entry(
                            glyph: CGGlyph(glyph.glyphID), font: font),
                        !entry.isEmpty
                    else { continue }
                    let glyphX = x + glyph.dx
                    let glyphY = y + glyph.dy
                    let destX =
                        ((glyphX + Float(entry.offsetX)) * pixelScale)
                        .rounded() / pixelScale
                    let destTop =
                        ((glyphY - Float(entry.topAboveBaseline)) * pixelScale)
                        .rounded() / pixelScale
                    let destX1 = destX + Float(entry.width) / pixelScale
                    let destY1 = destTop + Float(entry.height) / pixelScale
                    let u0 = Float(entry.x) / atlasSize
                    let v0 = Float(entry.y) / atlasSize
                    let u1 = Float(entry.x + entry.width) / atlasSize
                    let v1 = Float(entry.y + entry.height) / atlasSize
                    appendQuad(
                        x0: destX, y0: destTop, x1: destX1, y1: destY1,
                        r: r, g: g, b: b, a: a,
                        u0: u0, v0: v0, u1: u1, v1: v1, textured: 1)
                }
            }
        }
        return count
    }
}

/// Direct-frame Metal renderer (architecture §6.1–6.2): consumes
/// `KestrelRender.EncodedFrame` primitives straight from
/// `KestrelEditor` without a KDL1 encode/decode round trip.
///
/// - Shaders come from the build-time `.metal` source compiled into the
///   app's default `MTLLibrary` (no `makeLibrary(source:)`).
/// - Vertex/uniform buffers live in a three-slot ring guarded by a
///   per-slot semaphore; `waitUntilCompleted` is never called on the
///   frame path.
/// - One pipeline draws solid rects/carets and atlas-textured glyph
///   quads with alpha blending in frame paint order.
/// - Frames with empty damage are full redraws (clear + unclipped);
///   frames with damage load the retained target and replay vertices
///   under a scissor rect per damage region. The retained backing
///   texture forces a full redraw when it is first created or resized.
final class MetalEditorRenderer {
    /// Number of vertex/uniform ring slots (triple buffering).
    static let slotCount = 3
    /// Initial per-slot vertex capacity; slots grow on overflow only.
    static let initialVertexCapacity = 32_768

    static let vertexFunctionName = "metalEditorVertex"
    static let fragmentFunctionName = "metalEditorFragment"

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: MetalEditorGlyphAtlas
    let signposter = OSSignposter(subsystem: "com.willcraig.kestrel", category: "EditorRender")

    /// Caret width in points (the frame caret primitive carries no
    /// width; the shell owns that platform choice). Matches the legacy
    /// renderer default.
    var caretWidthPoints: Float = 1.4

    /// Vertices built for the most recent `encode` (tests/telemetry).
    private(set) var lastVertexCount = 0
    /// Ring slot used by the most recent `encode`.
    private(set) var lastRingSlot = 0
    /// Whether the most recent `encode` took the full-redraw path.
    private(set) var didUseFullRedrawLastFrame = false

    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState

    private struct Slot {
        var vertexBuffer: MTLBuffer
        var vertexCapacity: Int
        var uniformBuffer: MTLBuffer
        let semaphore: DispatchSemaphore
    }

    private var slots: [Slot]
    private var nextSlotIndex = 0

    private var backingTexture: MTLTexture?
    private var backingNeedsFullRedraw = true

    /// Creates the renderer, or nil when Metal / shader library /
    /// pipeline creation is unavailable (the shell then falls back to
    /// UIKit text). The default path uses the app's build-time
    /// `default.metallib`; an explicit `library` is only for test
    /// harnesses/tools.
    init?(device: MTLDevice, library: MTLLibrary? = nil) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.atlas = MetalEditorGlyphAtlas(device: device)

        let resolvedLibrary: MTLLibrary
        if let library {
            resolvedLibrary = library
        } else {
            guard let defaultLibrary = device.makeDefaultLibrary() else { return nil }
            resolvedLibrary = defaultLibrary
        }
        guard let vertexFunction = resolvedLibrary.makeFunction(name: Self.vertexFunctionName),
            let fragmentFunction = resolvedLibrary.makeFunction(name: Self.fragmentFunctionName)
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
        let stride = MemoryLayout<MetalEditorRendererVertex>.stride
        func attribute(_ index: Int, offset: Int, format: MTLVertexFormat) {
            vertexDescriptor.attributes[index].offset = offset
            vertexDescriptor.attributes[index].format = format
            vertexDescriptor.attributes[index].bufferIndex = 0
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
        // Glyph quads are sized 1 texel = 1 device pixel and snapped to
        // the pixel grid above, so nearest sampling reproduces each
        // rasterized texel exactly.
        samplerDescriptor.minFilter = .nearest
        samplerDescriptor.magFilter = .nearest
        samplerDescriptor.sAddressMode = .clampToZero
        samplerDescriptor.tAddressMode = .clampToZero
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        samplerState = sampler

        let vertexStride = MemoryLayout<MetalEditorRendererVertex>.stride
        let uniformLength = max(
            MemoryLayout<MetalEditorRendererUniforms>.stride, 16)
        var builtSlots: [Slot] = []
        builtSlots.reserveCapacity(Self.slotCount)
        for _ in 0..<Self.slotCount {
            guard
                let vertexBuffer = device.makeBuffer(
                    length: Self.initialVertexCapacity * vertexStride,
                    options: [.storageModeShared]),
                let uniformBuffer = device.makeBuffer(
                    length: uniformLength, options: [.storageModeShared])
            else { return nil }
            builtSlots.append(
                Slot(
                    vertexBuffer: vertexBuffer,
                    vertexCapacity: Self.initialVertexCapacity,
                    uniformBuffer: uniformBuffer,
                    semaphore: DispatchSemaphore(value: 1)))
        }
        slots = builtSlots
    }

    // MARK: - Frame encode

    /// Encodes one direct frame into `target` on `commandBuffer`.
    ///
    /// - Parameter clearColor: used on full redraws (empty damage).
    /// - Returns: true when the frame was accepted and encoded (the
    ///   caller must commit `commandBuffer` so the ring slot is
    ///   released); false when no render encoder could be created.
    @discardableResult
    func encode(
        frame: EncodedFrame,
        into target: MTLTexture,
        on commandBuffer: MTLCommandBuffer,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        encode(
            frame: frame, into: target, on: commandBuffer, font: font,
            scale: scale, clearColor: clearColor, forceFullRedraw: false)
    }

    @discardableResult
    private func encode(
        frame: EncodedFrame,
        into target: MTLTexture,
        on commandBuffer: MTLCommandBuffer,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor,
        forceFullRedraw: Bool
    ) -> Bool {
        let interval = signposter.beginInterval("FrameEncodeDirect")
        defer { signposter.endInterval("FrameEncodeDirect", interval) }

        let sanitizedScale = max(1, scale)
        let scaleFloat = Float(sanitizedScale)
        let fontHandle = atlas.fontHandle(for: font, scale: sanitizedScale)
        let fullRedraw = forceFullRedraw || frame.isFullRedraw
        let requiredCapacity = MetalEditorVertexEncoder.requiredVertexCapacity(for: frame)

        let slotIndex = nextSlotIndex
        nextSlotIndex = (nextSlotIndex + 1) % Self.slotCount
        let semaphore = slots[slotIndex].semaphore
        semaphore.wait()

        guard ensureCapacity(forSlot: slotIndex, required: requiredCapacity) else {
            semaphore.signal()
            return false
        }

        // Write this slot's small uniform block and vertices through
        // raw pointers (no per-primitive arrays, closures, or Strings).
        let uniforms = slots[slotIndex].uniformBuffer.contents()
            .bindMemory(to: MetalEditorRendererUniforms.self, capacity: 1)
        uniforms.pointee = MetalEditorRendererUniforms(
            viewportWidth: Float(target.width),
            viewportHeight: Float(target.height))

        let vertexCapacity = slots[slotIndex].vertexCapacity
        let vertices = slots[slotIndex].vertexBuffer.contents()
            .bindMemory(to: MetalEditorRendererVertex.self, capacity: vertexCapacity)
        let vertexCount = MetalEditorVertexEncoder.encode(
            frame: frame,
            atlas: atlas,
            font: fontHandle,
            scale: scaleFloat,
            caretWidthPoints: caretWidthPoints,
            into: vertices,
            capacity: vertexCapacity)

        lastVertexCount = vertexCount
        lastRingSlot = slotIndex
        didUseFullRedrawLastFrame = fullRedraw

        if vertexCount == 0 && !fullRedraw {
            semaphore.signal()
            return true
        }

        let passDescriptor = MTLRenderPassDescriptor()
        guard let attachment = passDescriptor.colorAttachments[0] else {
            semaphore.signal()
            return false
        }
        attachment.texture = target
        attachment.loadAction = fullRedraw ? .clear : .load
        attachment.clearColor = clearColor
        attachment.storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else {
            semaphore.signal()
            return false
        }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBuffer(slots[slotIndex].vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBuffer(slots[slotIndex].uniformBuffer, offset: 0, index: 1)
        if let atlasTexture = atlas.texture {
            encoder.setFragmentTexture(atlasTexture, index: 0)
        }
        encoder.setFragmentSamplerState(samplerState, index: 0)

        if fullRedraw {
            if vertexCount > 0 {
                encoder.drawPrimitives(
                    type: .triangle, vertexStart: 0, vertexCount: vertexCount)
            }
        } else if vertexCount > 0 {
            for damage in frame.damage {
                if let scissor = Self.scissorRect(
                    for: damage,
                    targetWidth: target.width,
                    targetHeight: target.height,
                    scale: scaleFloat)
                {
                    encoder.setScissorRect(scissor)
                    encoder.drawPrimitives(
                        type: .triangle, vertexStart: 0, vertexCount: vertexCount)
                }
            }
        }
        encoder.endEncoding()

        if vertexCount > 0 || fullRedraw {
            commandBuffer.addCompletedHandler { _ in
                semaphore.signal()
            }
        } else {
            semaphore.signal()
        }
        return true
    }

    /// Renders a frame via the retained backing texture and presents
    /// the blit result on `drawable`. The live path: creates one command
    /// buffer, encodes into the private retained texture, blits to the
    /// drawable, then presents and commits.
    @discardableResult
    func render(
        frame: EncodedFrame,
        to drawable: CAMetalDrawable,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        let drawableSize = CGSize(
            width: drawable.texture.width, height: drawable.texture.height)
        guard let backing = backingTextureInSize(drawableSize) else { return false }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        let forceFull = backingNeedsFullRedraw
        let ok = encode(
            frame: frame,
            into: backing,
            on: commandBuffer,
            font: font,
            scale: scale,
            clearColor: clearColor,
            forceFullRedraw: forceFull)
        guard ok else { return false }
        backingNeedsFullRedraw = false
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(
                from: backing,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: backing.width, height: backing.height, depth: 1),
                to: drawable.texture,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    /// Acquires the next drawable from `layer` and renders; returns
    /// false without encoding when the layer has no drawable (skip the
    /// frame, matching the architecture contract).
    @discardableResult
    func render(
        frame: EncodedFrame,
        to layer: CAMetalLayer,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor
    ) -> Bool {
        guard let drawable = layer.nextDrawable() else { return false }
        return render(
            frame: frame, to: drawable, font: font, scale: scale, clearColor: clearColor)
    }

    // MARK: - Hit / ring helpers

    /// Scissor rect for one damage rect, clamped to the target. Same
    /// rounding/clamping as the legacy renderer so damage semantics are
    /// preserved.
    static func scissorRect(
        for damage: DamageRect,
        targetWidth: Int,
        targetHeight: Int,
        scale: Float
    ) -> MTLScissorRect? {
        let x = max(0, Int((damage.x * scale).rounded(.down)))
        let y = max(0, Int((damage.y * scale).rounded(.down)))
        let width = Int((damage.w * scale).rounded(.up))
        let height = Int((damage.h * scale).rounded(.up))
        guard width > 0, height > 0, x < targetWidth, y < targetHeight else { return nil }
        return MTLScissorRect(
            x: x, y: y,
            width: min(width, targetWidth - x),
            height: min(height, targetHeight - y))
    }

    /// Per-slot vertex capacity (tests/telemetry): slots start at
    /// `initialVertexCapacity` and grow only on overflow.
    func vertexCapacity(forSlot slot: Int) -> Int {
        precondition(slot >= 0 && slot < Self.slotCount)
        return slots[slot].vertexCapacity
    }

    private func ensureCapacity(forSlot index: Int, required: Int) -> Bool {
        if required <= slots[index].vertexCapacity { return true }
        let stride = MemoryLayout<MetalEditorRendererVertex>.stride
        let doubled =
            slots[index].vertexCapacity <= Int.max / 2
            ? slots[index].vertexCapacity * 2 : Int.max
        let newCapacity = max(required, max(Self.initialVertexCapacity, doubled))
        guard newCapacity > 0, newCapacity <= Int.max / stride else { return false }
        guard
            let buffer = device.makeBuffer(
                length: newCapacity * stride, options: [.storageModeShared])
        else { return false }
        slots[index].vertexBuffer = buffer
        slots[index].vertexCapacity = newCapacity
        return true
    }

    private func backingTextureInSize(_ size: CGSize) -> MTLTexture? {
        if let backingTexture,
            backingTexture.width == Int(size.width),
            backingTexture.height == Int(size.height)
        {
            return backingTexture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: max(1, Int(size.width)),
            height: max(1, Int(size.height)),
            mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let texture = device.makeTexture(descriptor: descriptor)
        backingTexture = texture
        backingNeedsFullRedraw = true
        return texture
    }
}
