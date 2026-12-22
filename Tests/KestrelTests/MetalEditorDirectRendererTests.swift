import CoreText
import KestrelEditor
import KestrelRender
import Metal
import UIKit
import XCTest

@testable import Kestrel

/// Focused direct-frame renderer tests (architecture §6.1–6.2):
/// geometry/vertex encoding parity with the legacy KDL1/display-list
/// renderer, atlas key parity, damage/full-redraw semantics, the
/// three-slot ring, and offscreen Metal readback. No timing or
/// allocation claims are made here.
final class MetalEditorDirectRendererTests: XCTestCase {
    private lazy var testFont: CTFont? = CTFontCreateUIFontForLanguage(
        .userFixedPitch, 17, nil)

    private func font() throws -> CTFont {
        try XCTUnwrap(testFont)
    }

    private func glyphID(_ string: String, font: CTFont) throws -> UInt32 {
        let scalars = Array(string.utf16)
        guard !scalars.isEmpty else { return 0 }
        var utf16 = scalars
        var glyphs = [CGGlyph](repeating: 0, count: scalars.count)
        let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, scalars.count)
        XCTAssertTrue(ok, "font must resolve \(string)")
        return UInt32(glyphs[0])
    }

    private func directFrame(from frame: DisplayListFrame) -> EncodedFrame {
        let damage = frame.damage.map {
            DamageRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
        }
        var primitives: [KestrelRender.EncodedPrimitive] = []
        primitives.reserveCapacity(frame.primitives.count)
        for primitive in frame.primitives {
            switch primitive {
            case .rect(let x, let y, let w, let h, let rgba):
                primitives.append(.rect(x: x, y: y, w: w, h: h, rgba: rgba))
            case .glyphRun(let x, let y, let rgba, let glyphs):
                let converted = glyphs.map {
                    KestrelRender.EncodedGlyph(glyphID: $0.glyphID, dx: $0.dx, dy: $0.dy)
                }
                primitives.append(.glyphRun(x: x, y: y, rgba: rgba, glyphs: converted))
            case .caret(let x, let y, let h, let rgba):
                primitives.append(.caret(x: x, y: y, h: h, rgba: rgba))
            }
        }
        return EncodedFrame(damage: damage, primitives: primitives)
    }

    // MARK: - Pure vertex encoding and atlas tests (no Metal device)

    func testVertexEncoderPreservesPaintOrderAndGeometry() throws {
        let scale: Float = 2
        let font = try font()
        let atlas = MetalEditorGlyphAtlas(device: nil)
        let handle = atlas.fontHandle(for: font, scale: CGFloat(scale))
        let glyphA = try glyphID("A", font: font)
        let space = try glyphID(" ", font: font)

        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 10, h: 5, rgba: 0xFF00_00FF),
            .rect(x: 5, y: 5, w: 0, h: 5, rgba: 0x00FF_00FF),  // skipped
            .glyphRun(
                x: 3, y: 8, rgba: 0x00FF_00FF,
                glyphs: [
                    KestrelRender.EncodedGlyph(glyphID: glyphA, dx: 0, dy: 0),
                    KestrelRender.EncodedGlyph(glyphID: space, dx: 4, dy: 0),  // empty
                    KestrelRender.EncodedGlyph(glyphID: 0x1_0000, dx: 8, dy: 0),  // > UInt16
                ]),
            .caret(x: 12, y: 2, h: 9, rgba: 0x0000_FFFF),
        ])

        // Upper bound counts every emitted rect/caret and every glyph.
        XCTAssertEqual(
            MetalEditorVertexEncoder.requiredVertexCapacity(for: frame),
            6 + 6 * 3 + 6)

        var zero = MetalEditorRendererVertex(
            x: 0, y: 0, r: 0, g: 0, b: 0, a: 0, u: 0, v: 0, textured: 0)
        var vertices = [MetalEditorRendererVertex](repeating: zero, count: 128)
        let capacity = vertices.count
        let count = vertices.withUnsafeMutableBufferPointer { buffer -> Int in
            MetalEditorVertexEncoder.encode(
                frame: frame, atlas: atlas, font: handle, scale: scale,
                caretWidthPoints: 1.4, into: buffer.baseAddress!, capacity: capacity)
        }
        XCTAssertEqual(count, 6 + 6 + 6, "rect + non-empty glyph + caret")
        zero = vertices[0]

        // Solid rect first, in the legacy six-vertex order, scaled to pixels.
        let rectPositions: [(Float, Float)] = [
            (0, 0), (20, 0), (0, 10), (20, 0), (20, 10), (0, 10),
        ]
        for (index, expected) in rectPositions.enumerated() {
            let v = vertices[index]
            XCTAssertEqual(v.x, expected.0, accuracy: 1e-4)
            XCTAssertEqual(v.y, expected.1, accuracy: 1e-4)
            XCTAssertEqual(v.r, 1, accuracy: 1e-4)
            XCTAssertEqual(v.g, 0, accuracy: 1e-4)
            XCTAssertEqual(v.b, 0, accuracy: 1e-4)
            XCTAssertEqual(v.a, 1, accuracy: 1e-4)
            XCTAssertEqual(v.textured, 0)
        }

        // Atlas glyph quad next, snapped to the device-pixel grid.
        let entry = try XCTUnwrap(atlas.entry(glyph: CGGlyph(glyphA), font: handle))
        XCTAssertFalse(entry.isEmpty)
        let pixelScale = scale
        let destX = ((3 + Float(entry.offsetX)) * pixelScale).rounded() / pixelScale
        let destTop = ((8 - Float(entry.topAboveBaseline)) * pixelScale).rounded() / pixelScale
        let destX1 = destX + Float(entry.width) / pixelScale
        let destY1 = destTop + Float(entry.height) / pixelScale
        let atlasSize = Float(atlas.textureSize)
        let glyphVertices = Array(vertices[6..<12])
        for v in glyphVertices {
            XCTAssertEqual(v.r, 0, accuracy: 1e-4)
            XCTAssertEqual(v.g, 1, accuracy: 1e-4)
            XCTAssertEqual(v.b, 0, accuracy: 1e-4)
            XCTAssertEqual(v.a, 1, accuracy: 1e-4)
            XCTAssertEqual(v.textured, 1)
        }
        XCTAssertEqual(glyphVertices[0].x, destX * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[0].y, destTop * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[2].x, destX * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[2].y, destY1 * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[5].x, destX * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[5].y, destY1 * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[4].x, destX1 * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[4].y, destY1 * scale, accuracy: 1e-3)
        XCTAssertEqual(glyphVertices[0].u, Float(entry.x) / atlasSize, accuracy: 1e-6)
        XCTAssertEqual(glyphVertices[0].v, Float(entry.y) / atlasSize, accuracy: 1e-6)
        XCTAssertEqual(
            glyphVertices[4].u, Float(entry.x + entry.width) / atlasSize, accuracy: 1e-6)
        XCTAssertEqual(
            glyphVertices[4].v, Float(entry.y + entry.height) / atlasSize, accuracy: 1e-6)

        // Caret last, on top of the glyph run.
        let caret = Array(vertices[12..<18])
        for v in caret {
            XCTAssertEqual(v.b, 1, accuracy: 1e-4)
            XCTAssertEqual(v.r, 0, accuracy: 1e-4)
            XCTAssertEqual(v.textured, 0)
        }
        XCTAssertEqual(caret[0].x, 24, accuracy: 1e-4)
        XCTAssertEqual(caret[0].y, 4, accuracy: 1e-4)
        XCTAssertEqual(caret[4].x, (12 + 1.4) * 2, accuracy: 1e-3)
        XCTAssertEqual(caret[4].y, 22, accuracy: 1e-4)
    }

    func testRequiredVertexCapacityHandlesEmptyAndDegenerateFrames() {
        XCTAssertEqual(
            MetalEditorVertexEncoder.requiredVertexCapacity(for: EncodedFrame()), 0)
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 0, h: 4, rgba: 0),
            .rect(x: 0, y: 0, w: 4, h: -1, rgba: 0),
            .caret(x: 0, y: 0, h: 0, rgba: 0),
            .glyphRun(x: 0, y: 0, rgba: 0, glyphs: []),
        ])
        XCTAssertEqual(MetalEditorVertexEncoder.requiredVertexCapacity(for: frame), 0)
    }

    func testAtlasEntryMatchesLegacyGlyphAtlasAndCachesByFontHandle() throws {
        let font = try font()
        let glyph = try glyphID("A", font: font)
        let scale: CGFloat = 2
        let legacy = GlyphAtlas(device: nil)
        let direct = MetalEditorGlyphAtlas(device: nil)

        let legacyEntry = try XCTUnwrap(
            legacy.entry(glyph: CGGlyph(glyph), font: font, scale: scale))
        let handle = direct.fontHandle(for: font, scale: scale)
        let directEntry = try XCTUnwrap(
            direct.entry(glyph: CGGlyph(glyph), font: handle))
        XCTAssertEqual(directEntry, legacyEntry)
        XCTAssertEqual(direct.cachedGlyphCount, 1)

        let second = direct.entry(glyph: CGGlyph(glyph), font: handle)
        XCTAssertEqual(second, directEntry)
        XCTAssertEqual(direct.cachedGlyphCount, 1)

        let sameHandle = direct.fontHandle(for: font, scale: scale)
        XCTAssertEqual(sameHandle.id, handle.id)
        let otherScale = direct.fontHandle(for: font, scale: 3)
        XCTAssertNotEqual(otherScale.id, handle.id)
        // Returning to the earlier scale reuses its registered font id.
        XCTAssertEqual(direct.fontHandle(for: font, scale: scale).id, handle.id)

        let space = try glyphID(" ", font: font)
        let empty = try XCTUnwrap(direct.entry(glyph: CGGlyph(space), font: handle))
        XCTAssertTrue(empty.isEmpty)
    }

    // MARK: - Scissor / damage math

    private func assertScissor(
        _ actual: MTLScissorRect?, _ expected: MTLScissorRect?,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        switch (actual, expected) {
        case (let a?, let e?):
            XCTAssertEqual(a.x, e.x, file: file, line: line)
            XCTAssertEqual(a.y, e.y, file: file, line: line)
            XCTAssertEqual(a.width, e.width, file: file, line: line)
            XCTAssertEqual(a.height, e.height, file: file, line: line)
        case (nil, nil):
            break
        default:
            XCTFail(
                "scissor mismatch: \(String(describing: actual)) vs \(String(describing: expected))",
                file: file, line: line)
        }
    }

    func testScissorRectMatchesLegacyRoundingAndClamping() {
        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: 0, y: 0, w: 16, h: 16),
                targetWidth: 32, targetHeight: 32, scale: 1),
            MTLScissorRect(x: 0, y: 0, width: 16, height: 16))

        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: -4, y: -4, w: 10, h: 10),
                targetWidth: 32, targetHeight: 32, scale: 1),
            MTLScissorRect(x: 0, y: 0, width: 10, height: 10))

        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: 28, y: 28, w: 10, h: 10),
                targetWidth: 32, targetHeight: 32, scale: 1),
            MTLScissorRect(x: 28, y: 28, width: 4, height: 4))

        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: 32, y: 0, w: 5, h: 5),
                targetWidth: 32, targetHeight: 32, scale: 1),
            nil)
        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: 0, y: 0, w: 0, h: 5),
                targetWidth: 32, targetHeight: 32, scale: 1),
            nil)

        assertScissor(
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: 0.2, y: 0.2, w: 1.1, h: 1.1),
                targetWidth: 32, targetHeight: 32, scale: 2),
            MTLScissorRect(x: 0, y: 0, width: 3, height: 3))
    }

    // MARK: - Offscreen Metal tests

    private func makeDirectRenderer(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> MetalEditorRenderer {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), file: file, line: line)
        return try XCTUnwrap(MetalEditorRenderer(device: device), file: file, line: line)
    }

    private func makeLegacyRenderer(
        device: MTLDevice, file: StaticString = #filePath, line: UInt = #line
    ) throws -> MetalDisplayListRenderer {
        try XCTUnwrap(MetalDisplayListRenderer(device: device), file: file, line: line)
    }

    private func makeTarget(device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func readbackFull(_ texture: MTLTexture) -> [UInt8] {
        let bytesPerRow = texture.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * texture.height)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.getBytes(
                base, bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0)
        }
        return bytes
    }

    private func readbackPixels(in texture: MTLTexture, region: MTLRegion) -> [UInt8] {
        let bytesPerRow = region.size.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * region.size.height)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.getBytes(
                base, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
        }
        return bytes
    }

    private func pixel(in texture: MTLTexture, x: Int, y: Int) -> (Int, Int, Int, Int) {
        let bytes = readbackPixels(in: texture, region: MTLRegionMake2D(x, y, 1, 1))
        return (Int(bytes[2]), Int(bytes[1]), Int(bytes[0]), Int(bytes[3]))
    }

    @discardableResult
    private func renderDirectAndWait(
        _ renderer: MetalEditorRenderer,
        frame: EncodedFrame,
        into target: MTLTexture,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
            XCTFail("no command buffer", file: file, line: line)
            return false
        }
        let done = expectation(description: "direct Metal frame completes")
        commandBuffer.addCompletedHandler { _ in done.fulfill() }
        let ok = renderer.encode(
            frame: frame, into: target, on: commandBuffer, font: font,
            scale: scale, clearColor: clearColor)
        XCTAssertTrue(ok, "frame must encode", file: file, line: line)
        guard ok else { return false }
        commandBuffer.commit()
        guard XCTWaiter.wait(for: [done], timeout: timeout) == .completed else {
            XCTFail("direct Metal frame timed out", file: file, line: line)
            return false
        }
        return true
    }

    @discardableResult
    private func renderLegacyAndWait(
        _ renderer: MetalDisplayListRenderer,
        frame: DisplayListFrame,
        into target: MTLTexture,
        font: CTFont,
        scale: CGFloat,
        clearColor: MTLClearColor,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let blob: [UInt8]
        do {
            blob = try DisplayListCodec.encode(frame)
        } catch {
            XCTFail("KDL1 encode failed: \(error)", file: file, line: line)
            return false
        }
        guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
            XCTFail("no command buffer", file: file, line: line)
            return false
        }
        let done = expectation(description: "legacy Metal frame completes")
        commandBuffer.addCompletedHandler { _ in done.fulfill() }
        let ok = renderer.encode(
            frameBytes: blob, into: target, on: commandBuffer, font: font,
            scale: scale, clearColor: clearColor)
        XCTAssertTrue(ok, "legacy frame must encode", file: file, line: line)
        guard ok else { return false }
        commandBuffer.commit()
        guard XCTWaiter.wait(for: [done], timeout: timeout) == .completed else {
            XCTFail("legacy Metal frame timed out", file: file, line: line)
            return false
        }
        return true
    }

    func testDirectRendererUsesThreeSlotRingAndGrowsOnlyOverflowingSlot() throws {
        XCTAssertEqual(MetalEditorRenderer.slotCount, 3)
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        let three = expectation(description: "three frames in flight")
        three.expectedFulfillmentCount = 3
        for expectedSlot in 0..<3 {
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            let frame = EncodedFrame(primitives: [
                .rect(
                    x: 0, y: 0, w: 32, h: 32,
                    rgba: UInt32(0xFF00_00FF) + UInt32(expectedSlot))
            ])
            XCTAssertTrue(
                renderer.encode(
                    frame: frame, into: target, on: buffer, font: ctFont,
                    scale: 1, clearColor: clear))
            XCTAssertEqual(renderer.lastRingSlot, expectedSlot)
            buffer.addCompletedHandler { _ in three.fulfill() }
            buffer.commit()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [three], timeout: 20), .completed)

        // Fourth frame wraps back to slot 0 after the first three complete.
        let fourth = expectation(description: "fourth frame completes")
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF_00FF)
        ])
        XCTAssertTrue(
            renderer.encode(
                frame: frame, into: target, on: buffer, font: ctFont,
                scale: 1, clearColor: clear))
        XCTAssertEqual(renderer.lastRingSlot, 0)
        buffer.addCompletedHandler { _ in fourth.fulfill() }
        buffer.commit()
        XCTAssertEqual(XCTWaiter.wait(for: [fourth], timeout: 20), .completed)

        // A frame requiring more than the initial capacity grows only
        // the slot it uses.
        let fresh = try makeDirectRenderer()
        for slot in 0..<MetalEditorRenderer.slotCount {
            XCTAssertEqual(
                fresh.vertexCapacity(forSlot: slot),
                MetalEditorRenderer.initialVertexCapacity)
        }
        let many = (0..<6000).map { _ in
            KestrelRender.EncodedPrimitive.rect(x: 0, y: 0, w: 1, h: 1, rgba: 0xFF00_00FF)
        }
        let largeFrame = EncodedFrame(primitives: many)
        let grown = expectation(description: "large frame completes")
        let largeBuffer = try XCTUnwrap(fresh.commandQueue.makeCommandBuffer())
        XCTAssertTrue(
            fresh.encode(
                frame: largeFrame, into: target, on: largeBuffer, font: ctFont,
                scale: 1, clearColor: clear))
        XCTAssertEqual(fresh.lastRingSlot, 0)
        XCTAssertEqual(fresh.lastVertexCount, 6000 * 6)
        largeBuffer.addCompletedHandler { _ in grown.fulfill() }
        largeBuffer.commit()
        XCTAssertEqual(XCTWaiter.wait(for: [grown], timeout: 20), .completed)
        XCTAssertGreaterThan(
            fresh.vertexCapacity(forSlot: 0),
            MetalEditorRenderer.initialVertexCapacity)
        for slot in 1..<MetalEditorRenderer.slotCount {
            XCTAssertEqual(
                fresh.vertexCapacity(forSlot: slot),
                MetalEditorRenderer.initialVertexCapacity)
        }
    }

    func testDirectFullRectFillsTextureWithBackgroundColor() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF00_00FF)
        ])
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: target, font: try font(), scale: 1,
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))
        else { return }
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame)
        for (x, y) in [(0, 0), (31, 0), (0, 31), (31, 31), (16, 16)] {
            let p = pixel(in: target, x: x, y: y)
            XCTAssertEqual(p.0, 255, "red at (\(x),\(y)): \(p)")
            XCTAssertEqual(p.1, 0)
            XCTAssertEqual(p.2, 0)
            XCTAssertEqual(p.3, 255)
        }
    }

    func testDirectRectPositionIsTopLeftOrigin() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 8, rgba: 0x00FF_00FF)
        ])
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: target, font: try font(), scale: 1,
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))
        else { return }
        XCTAssertEqual(pixel(in: target, x: 16, y: 2).1, 255)
        XCTAssertEqual(pixel(in: target, x: 16, y: 30).1, 0)
    }

    func testDirectDamageRedrawOnlyRepaintsDamagedRegion() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let full = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF00_00FF)
        ])
        guard
            renderDirectAndWait(
                renderer, frame: full, into: target, font: ctFont, scale: 1, clearColor: clear)
        else { return }

        let partial = EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 16, h: 16)],
            primitives: [.rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF_00FF)])
        guard
            renderDirectAndWait(
                renderer, frame: partial, into: target, font: ctFont, scale: 1, clearColor: clear)
        else { return }
        XCTAssertFalse(renderer.didUseFullRedrawLastFrame)
        XCTAssertEqual(pixel(in: target, x: 4, y: 4).1, 255)
        let untouched = pixel(in: target, x: 28, y: 28)
        XCTAssertEqual(untouched.0, 255)
        XCTAssertEqual(untouched.1, 0)
        let bottomLeft = pixel(in: target, x: 4, y: 28)
        XCTAssertEqual(bottomLeft.0, 255)

        // Scaling scales the scissor rect into device pixels too.
        let scaledTarget = try makeTarget(device: renderer.device, width: 64, height: 64)
        guard
            renderDirectAndWait(
                renderer, frame: full, into: scaledTarget, font: ctFont, scale: 2,
                clearColor: clear)
        else { return }
        guard
            renderDirectAndWait(
                renderer, frame: partial, into: scaledTarget, font: ctFont, scale: 2,
                clearColor: clear)
        else { return }
        XCTAssertEqual(pixel(in: scaledTarget, x: 8, y: 8).1, 255)
        XCTAssertEqual(pixel(in: scaledTarget, x: 20, y: 20).1, 255)
        XCTAssertEqual(pixel(in: scaledTarget, x: 48, y: 48).0, 255)
    }

    func testDirectFullRedrawClearsEvenWithNoPrimitives() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 16, height: 16)
        let ctFont = try font()
        let black = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard
            renderDirectAndWait(
                renderer,
                frame: EncodedFrame(primitives: [
                    .rect(x: 0, y: 0, w: 16, h: 16, rgba: 0xFF00_00FF)
                ]), into: target, font: ctFont, scale: 1, clearColor: black)
        else { return }
        XCTAssertEqual(pixel(in: target, x: 8, y: 8).0, 255)

        // Empty damage = full redraw; the clear colour must replace the
        // old content even when the frame has no drawable primitives.
        XCTAssertTrue(
            renderDirectAndWait(
                renderer, frame: EncodedFrame(), into: target, font: ctFont, scale: 1,
                clearColor: MTLClearColor(red: 0, green: 0, blue: 1, alpha: 1)))
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame)
        XCTAssertEqual(renderer.lastVertexCount, 0)
        let p = pixel(in: target, x: 8, y: 8)
        XCTAssertEqual(p.0, 0)
        XCTAssertEqual(p.1, 0)
        XCTAssertEqual(p.2, 255)
        XCTAssertEqual(p.3, 255)
    }

    func testDirectGlyphRunDrawsInkInExpectedPlace() throws {
        let renderer = try makeDirectRenderer()
        let ctFont = try font()
        let glyphA = try glyphID("A", font: ctFont)
        let target = try makeTarget(device: renderer.device, width: 200, height: 64)
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 100, h: 32, rgba: 0x282A_36FF),
            .glyphRun(
                x: 8, y: 24, rgba: 0xF8F8_F2FF,
                glyphs: [
                    KestrelRender.EncodedGlyph(glyphID: glyphA, dx: 0, dy: 0)
                ]),
        ])
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: target, font: ctFont, scale: 2,
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))
        else { return }
        XCTAssertEqual(renderer.lastVertexCount, 12)
        var inkPixels = 0
        let region = readbackPixels(in: target, region: MTLRegionMake2D(0, 0, 140, 64))
        for i in stride(from: 0, to: region.count, by: 4) {
            if Int(region[i + 2]) > 120 { inkPixels += 1 }
        }
        XCTAssertGreaterThan(inkPixels, 50, "the 'A' glyph must rasterize and draw")
        let background = pixel(in: target, x: 190, y: 50)
        XCTAssertLessThanOrEqual(abs(background.0 - 0x28), 8)
        XCTAssertLessThanOrEqual(abs(background.1 - 0x2A), 8)
        XCTAssertLessThanOrEqual(abs(background.2 - 0x36), 8)
    }

    func testDirectRendererMatchesLegacyKDL1RendererPixels() throws {
        let renderer = try makeDirectRenderer()
        let legacy = try makeLegacyRenderer(device: renderer.device)
        let ctFont = try font()
        let glyphA = try glyphID("A", font: ctFont)
        let glyphB = try glyphID("B", font: ctFont)
        let appFrame = DisplayListFrame(primitives: [
            .rect(x: 0, y: 0, w: 100, h: 32, rgba: 0x282A_36FF),
            .rect(x: 8, y: 4, w: 20, h: 12, rgba: 0x4447_5A99),
            .glyphRun(
                x: 8, y: 20, rgba: 0xF8F8_F2FF,
                glyphs: [
                    Kestrel.EncodedGlyph(glyphID: glyphA, dx: 0, dy: 0),
                    Kestrel.EncodedGlyph(glyphID: glyphB, dx: 8.5, dy: 0),
                ]),
            .caret(x: 14, y: 4, h: 16, rgba: 0xF8F8_F2FF),
        ])
        let direct = directFrame(from: appFrame)
        let directTarget = try makeTarget(device: renderer.device, width: 200, height: 64)
        let legacyTarget = try makeTarget(device: renderer.device, width: 200, height: 64)
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard
            renderDirectAndWait(
                renderer, frame: direct, into: directTarget, font: ctFont,
                scale: 2, clearColor: clear)
        else { return }
        guard
            renderLegacyAndWait(
                legacy, frame: appFrame, into: legacyTarget, font: ctFont,
                scale: 2, clearColor: clear)
        else { return }
        XCTAssertEqual(renderer.lastVertexCount, legacy.lastVertexCount)
        XCTAssertEqual(
            readbackFull(directTarget), readbackFull(legacyTarget),
            "direct frame path must match the legacy KDL1 renderer exactly")
    }

    func testDirectEngineFrameMatchesKDL1DecodedRender() throws {
        let renderer = try makeDirectRenderer()
        let ctFont = try font()
        let editor = Editor.fromText("fn main() {}\nsecond\n")
        let frame = editor.frameWithTheme(Viewport(0, 2, 400), theme: .default)
        let blob = try KestrelRender.encode(frame)
        let decoded = try KestrelRender.decode(blob)
        XCTAssertEqual(decoded, frame)
        let damage = try XCTUnwrap(frame.damage.first)
        let scale: CGFloat = 2
        let width = max(1, Int((damage.w * Float(scale)).rounded(.up)))
        let height = max(1, Int((damage.h * Float(scale)).rounded(.up)))
        let targetA = try makeTarget(device: renderer.device, width: width, height: height)
        let targetB = try makeTarget(device: renderer.device, width: width, height: height)
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // Engine frames carry a full-viewport damage rect rather than an
        // empty damage list, so seed both targets with a full clear.
        guard
            renderDirectAndWait(
                renderer, frame: EncodedFrame(), into: targetA, font: ctFont,
                scale: scale, clearColor: clear)
        else { return }
        guard
            renderDirectAndWait(
                renderer, frame: EncodedFrame(), into: targetB, font: ctFont,
                scale: scale, clearColor: clear)
        else { return }
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: targetA, font: ctFont,
                scale: scale, clearColor: clear)
        else { return }
        XCTAssertFalse(renderer.didUseFullRedrawLastFrame)
        XCTAssertGreaterThan(renderer.lastVertexCount, 0)
        guard
            renderDirectAndWait(
                renderer, frame: decoded, into: targetB, font: ctFont,
                scale: scale, clearColor: clear)
        else { return }
        XCTAssertEqual(readbackFull(targetA), readbackFull(targetB))
    }
}
