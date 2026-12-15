import CoreText
import Metal
import UIKit
import XCTest

@testable import Kestrel

/// Offscreen Metal render tests (issue #3): encode real display-list
/// frames, render them into shared textures, and read pixels back.
/// These catch coordinate flips (shader NDC, scissor origin, atlas
/// row order) that pure logic tests cannot. Skipped when the host
/// has no Metal device.
final class MetalEditorRenderTests: XCTestCase {
    private func makeRenderer() throws -> MetalDisplayListRenderer {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        return try XCTUnwrap(MetalDisplayListRenderer(device: device))
    }

    private func makeTarget(device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    /// Reads one pixel as (r, g, b, a) 0...255 from a .bgra8Unorm texture.
    private func pixel(in texture: MTLTexture, x: Int, y: Int) -> (Int, Int, Int, Int) {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: texture.width * 4,
                             from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        }
        // .bgra8Unorm byte order in memory: B, G, R, A.
        return (Int(bytes[2]), Int(bytes[1]), Int(bytes[0]), Int(bytes[3]))
    }

    private func font() -> CTFont {
        MetalEditorView.ctFont(
            from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    }

    func testFullRectFillsTextureWithBackgroundColor() throws {
        let renderer = try makeRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let frame = DisplayListFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF0000FF), // opaque red
        ])
        let blob = try DisplayListCodec.encode(frame)
        XCTAssertTrue(renderer.renderOffscreen(
            frameBytes: blob, into: target, font: font(), scale: 1,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)))

        for (x, y) in [(0, 0), (31, 0), (0, 31), (31, 31), (16, 16)] {
            let p = pixel(in: target, x: x, y: y)
            XCTAssertEqual(p.0, 255, "red at (\(x),\(y)): \(p)")
            XCTAssertEqual(p.1, 0)
            XCTAssertEqual(p.2, 0)
            XCTAssertEqual(p.3, 255)
        }
    }

    func testRectPositionIsTopLeftOrigin() throws {
        // A rect at y=0 (top) must land in the top rows of the texture,
        // not the bottom — this pins the shader's y-down mapping.
        let renderer = try makeRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let frame = DisplayListFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 8, rgba: 0x00FF00FF), // opaque green, top band
        ])
        let blob = try DisplayListCodec.encode(frame)
        renderer.renderOffscreen(
            frameBytes: blob, into: target, font: font(), scale: 1,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))

        XCTAssertEqual(pixel(in: target, x: 16, y: 2).1, 255, "top band must be green")
        XCTAssertEqual(pixel(in: target, x: 16, y: 30).1, 0, "bottom must not be green")
    }

    func testDamageRedrawOnlyRepaintsDamagedRegion() throws {
        let renderer = try makeRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let ctFont = font()

        let full = DisplayListFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF0000FF),
        ])
        renderer.renderOffscreen(
            frameBytes: try DisplayListCodec.encode(full), into: target,
            font: ctFont, scale: 1,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))

        // Partial frame: green rect everywhere, but only the top-left
        // 16×16 quadrant is damaged.
        let partial = DisplayListFrame(
            damage: [DisplayListDamageRect(x: 0, y: 0, w: 16, h: 16)],
            primitives: [.rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF00FF)])
        renderer.renderOffscreen(
            frameBytes: try DisplayListCodec.encode(partial), into: target,
            font: ctFont, scale: 1,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 1, alpha: 1))

        XCTAssertEqual(pixel(in: target, x: 4, y: 4).1, 255,
                       "damaged quadrant must repaint green")
        let untouched = pixel(in: target, x: 28, y: 28)
        XCTAssertEqual(untouched.0, 255, "undamaged region must stay red: \(untouched)")
        XCTAssertEqual(untouched.1, 0)
        let bottomLeft = pixel(in: target, x: 4, y: 28)
        XCTAssertEqual(bottomLeft.0, 255, "bottom-left is outside damage (scissor y-flip check)")
    }

    func testGlyphRunDrawsInkInExpectedPlace() throws {
        let renderer = try makeRenderer()
        let metrics = EditorFontMetrics.metrics(for: font())
        let target = try makeTarget(device: renderer.device, width: 200, height: 64)
        let builder = EditorFrameBuilder()
        let frame = builder.build(
            text: "A", viewportSize: CGSize(width: 100, height: 32),
            scrollOffset: .zero, caretCharIndex: 1, selection: nil,
            font: font(), metrics: metrics)
        renderer.renderOffscreen(
            frameBytes: try DisplayListCodec.encode(frame), into: target,
            font: font(), scale: 2,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))

        // Bright ink (foreground) must exist in the glyph's expected
        // region: the first line, starting at the left inset. The
        // texture is 200px wide (100pt @2x), so scan the left half.
        var inkPixels = 0
        var regionBytes = [UInt8](repeating: 0, count: 140 * 64 * 4)
        regionBytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            target.getBytes(base, bytesPerRow: 200 * 4,
                            from: MTLRegionMake2D(0, 0, 140, 64), mipmapLevel: 0)
        }
        for i in stride(from: 0, to: regionBytes.count, by: 4) {
            let brightness = Int(regionBytes[i + 2]) // R channel headroom
            if brightness > 120 { inkPixels += 1 }
        }
        XCTAssertGreaterThan(inkPixels, 50, "the 'A' glyph must rasterize and draw")

        // The far-right background (past the viewport points the frame
        // was built for... frame bg covers 100pt=200px so check the
        // bottom rows below the line instead) stays the theme color.
        let bg = pixel(in: target, x: 190, y: 50)
        XCTAssertLessThanOrEqual(abs(bg.0 - 0x28), 8)
        XCTAssertLessThanOrEqual(abs(bg.1 - 0x2A), 8)
        XCTAssertLessThanOrEqual(abs(bg.2 - 0x36), 8)
    }

    func testSixtyLineFrameEncodesWithinFrameBudget() throws {
        let renderer = try makeRenderer()
        let metrics = EditorFontMetrics.metrics(for: font())
        let text = (0..<60)
            .map { index in "def solve_\(index)(values):  return sum(values) + \(index)" }
            .joined(separator: "\n")
        let builder = EditorFrameBuilder()
        let frame = builder.build(
            text: text, viewportSize: CGSize(width: 900, height: 1300),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font(), metrics: metrics)
        let blob = try DisplayListCodec.encode(frame)
        let target = try makeTarget(device: renderer.device, width: 900, height: 1300)

        // Warm up (shader/pipeline/atlas), then time GPU encode only —
        // submission without per-iteration waits, one wait at the end.
        renderer.renderOffscreen(
            frameBytes: blob, into: target, font: font(), scale: 1,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))

        let iterations = 30
        let start = Date()
        for iteration in 0..<iterations {
            guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
                XCTFail("no command buffer")
                return
            }
            renderer.encode(frameBytes: blob, into: target, on: commandBuffer,
                            font: font(), scale: 1,
                            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))
            commandBuffer.commit()
            if iteration == iterations - 1 { commandBuffer.waitUntilCompleted() }
        }
        let elapsed = Date().timeIntervalSince(start) / Double(iterations)
        print("60-line frame encode+submit: \(elapsed * 1000) ms/frame")
        XCTAssertLessThan(elapsed, 0.0083,
                          "60-line frame encode must fit the 8.3 ms ProMotion budget")
    }
}
