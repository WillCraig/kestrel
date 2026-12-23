import CoreText
import KestrelEditor
import KestrelRender
import KestrelText
import Metal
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

    // MARK: - Per-face CoreText frame helpers

    private struct RunGlyphRecord {
        var x: Float
        var y: Float
        var glyph: KestrelRender.EncodedGlyph
    }

    private func monoFont(_ size: CGFloat = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private func glyphRecords(in frame: EncodedFrame) -> [RunGlyphRecord] {
        var records: [RunGlyphRecord] = []
        for primitive in frame.primitives {
            if case .glyphRun(let x, let y, _, let glyphs) = primitive {
                for glyph in glyphs {
                    records.append(RunGlyphRecord(x: x, y: y, glyph: glyph))
                }
            }
        }
        return records
    }

    private func encodeVertices(
        frame: EncodedFrame,
        atlas: MetalEditorGlyphAtlas,
        primaryHandle: MetalEditorGlyphAtlas.FontHandle,
        scale: Float
    ) -> [MetalEditorRendererVertex] {
        let capacity = MetalEditorVertexEncoder.requiredVertexCapacity(for: frame)
        var vertices = [MetalEditorRendererVertex](
            repeating: MetalEditorRendererVertex(
                x: 0, y: 0, r: 0, g: 0, b: 0, a: 0, u: 0, v: 0, textured: 0),
            count: max(1, capacity))
        let count = vertices.withUnsafeMutableBufferPointer { buffer in
            MetalEditorVertexEncoder.encode(
                frame: frame, atlas: atlas, font: primaryHandle, scale: scale,
                caretWidthPoints: 1.4, into: buffer.baseAddress!, capacity: capacity)
        }
        return Array(vertices.prefix(count))
    }

    private func expectedVertexCount(
        frame: EncodedFrame,
        atlas: MetalEditorGlyphAtlas,
        primaryHandle: MetalEditorGlyphAtlas.FontHandle,
        scale: Float
    ) -> Int {
        var total = 0
        for primitive in frame.primitives {
            switch primitive {
            case .rect(_, _, let w, let h, _):
                if w > 0, h > 0 { total += 6 }
            case .caret(_, _, let h, _):
                if h > 0 { total += 6 }
            case .glyphRun(_, _, _, let glyphs):
                for glyph in glyphs {
                    guard glyph.glyphID <= UInt32(UInt16.max) else { continue }
                    let handle: MetalEditorGlyphAtlas.FontHandle?
                    if let identity = glyph.faceIdentity {
                        handle = atlas.fontHandle(
                            for: identity, scale: primaryHandle.scale)
                    } else {
                        handle = primaryHandle
                    }
                    guard let handle,
                        let entry = atlas.entry(
                            glyph: CGGlyph(glyph.glyphID), font: handle),
                        !entry.isEmpty
                    else { continue }
                    total += 6
                }
            }
        }
        return total
    }

    private func containsVertex(
        entry: GlyphAtlasEntry,
        atlasSize: Int,
        in vertices: [MetalEditorRendererVertex]
    ) -> Bool {
        let u0 = Float(entry.x) / Float(atlasSize)
        let v0 = Float(entry.y) / Float(atlasSize)
        return vertices.contains { vertex in
            vertex.textured == 1
                && abs(vertex.u - u0) <= 1e-6
                && abs(vertex.v - v0) <= 1e-6
        }
    }

    private func strippingFaceIdentities(from frame: EncodedFrame) -> EncodedFrame {
        let primitives = frame.primitives.map { primitive -> KestrelRender.EncodedPrimitive in
            switch primitive {
            case .rect(let x, let y, let w, let h, let rgba):
                return .rect(x: x, y: y, w: w, h: h, rgba: rgba)
            case .glyphRun(let x, let y, let rgba, let glyphs):
                return .glyphRun(
                    x: x, y: y, rgba: rgba,
                    glyphs: glyphs.map {
                        KestrelRender.EncodedGlyph(
                            glyphID: $0.glyphID, dx: $0.dx, dy: $0.dy)
                    })
            case .caret(let x, let y, let h, let rgba):
                return .caret(x: x, y: y, h: h, rgba: rgba)
            }
        }
        return EncodedFrame(damage: frame.damage, primitives: primitives)
    }

    private func fallbackGlyphCells(
        in frame: EncodedFrame,
        atlas: MetalEditorGlyphAtlas,
        scale: Float
    ) -> [(entry: GlyphAtlasEntry, rect: (x0: Int, y0: Int, x1: Int, y1: Int))] {
        var cells: [(entry: GlyphAtlasEntry, rect: (x0: Int, y0: Int, x1: Int, y1: Int))] = []
        for record in glyphRecords(in: frame) {
            guard let identity = record.glyph.faceIdentity,
                record.glyph.glyphID <= UInt32(UInt16.max),
                let handle = atlas.fontHandle(for: identity, scale: CGFloat(scale)),
                let entry = atlas.entry(
                    glyph: CGGlyph(record.glyph.glyphID), font: handle),
                !entry.isEmpty
            else { continue }
            let glyphX = record.x + record.glyph.dx
            let glyphY = record.y + record.glyph.dy
            let x0 = Int(((glyphX + Float(entry.offsetX)) * scale).rounded())
            let y0 = Int(((glyphY - Float(entry.topAboveBaseline)) * scale).rounded())
            cells.append(
                (entry, (x0: x0, y0: y0, x1: x0 + entry.width, y1: y0 + entry.height)))
        }
        return cells
    }

    private func differingPixelCount(
        _ a: [UInt8],
        _ b: [UInt8],
        in rect: (x0: Int, y0: Int, x1: Int, y1: Int),
        textureWidth: Int,
        textureHeight: Int
    ) -> Int {
        let x0 = max(0, min(rect.x0, textureWidth))
        let x1 = max(0, min(rect.x1, textureWidth))
        let y0 = max(0, min(rect.y0, textureHeight))
        let y1 = max(0, min(rect.y1, textureHeight))
        guard x0 < x1, y0 < y1 else { return 0 }
        var count = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let offset = (y * textureWidth + x) * 4
                if a[offset] != b[offset] || a[offset + 1] != b[offset + 1]
                    || a[offset + 2] != b[offset + 2] || a[offset + 3] != b[offset + 3]
                {
                    count += 1
                }
            }
        }
        return count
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

    // Full GlyphFaceIdentity key: same PostScript name/size but a different
    // matrix/size/scale gets a distinct font ID/handle; repeated identity+
    // scale is stable, and reset keeps IDs/handles stable while clearing
    // glyph entries.
    func testAtlasKeysHandlesByFullGlyphFaceIdentityAndScale() throws {
        let font = monoFont(14)
        let identity = GlyphFaceIdentity(font: font)
        XCTAssertEqual(identity.postScriptName, "Menlo-Regular")
        let differentMatrix = GlyphFaceIdentity(
            postScriptName: identity.postScriptName,
            pointSize: identity.pointSize,
            symbolicTraits: identity.symbolicTraits,
            matrix: GlyphFaceIdentity.Matrix(a: 2, b: 0.5, c: -0.25, d: 1.5),
            variations: identity.variations)
        let differentSize = GlyphFaceIdentity(
            postScriptName: identity.postScriptName,
            pointSize: 16,
            symbolicTraits: identity.symbolicTraits,
            matrix: identity.matrix,
            variations: identity.variations)
        XCTAssertNotEqual(differentMatrix, identity)
        XCTAssertNotEqual(differentSize, identity)

        let atlas = MetalEditorGlyphAtlas(device: nil)
        let primary = atlas.fontHandle(for: font, scale: 2)
        let fromIdentity = try XCTUnwrap(
            atlas.fontHandle(for: identity, scale: 2))
        XCTAssertEqual(
            fromIdentity.id, primary.id,
            "primary font and its captured identity share one cached handle")
        let matrixHandle = try XCTUnwrap(
            atlas.fontHandle(for: differentMatrix, scale: 2))
        let sizeHandle = try XCTUnwrap(
            atlas.fontHandle(for: differentSize, scale: 2))
        XCTAssertNotEqual(matrixHandle.id, primary.id)
        XCTAssertNotEqual(sizeHandle.id, primary.id)
        XCTAssertNotEqual(matrixHandle.id, sizeHandle.id)
        XCTAssertFalse(CFEqual(matrixHandle.font, primary.font))
        let actualMatrix = CTFontGetMatrix(matrixHandle.font)
        XCTAssertEqual(Float(actualMatrix.a), 2, accuracy: 1e-4)
        XCTAssertEqual(Float(actualMatrix.b), 0.5, accuracy: 1e-4)
        XCTAssertEqual(Float(actualMatrix.c), -0.25, accuracy: 1e-4)
        XCTAssertEqual(Float(actualMatrix.d), 1.5, accuracy: 1e-4)

        XCTAssertEqual(
            atlas.fontHandle(for: differentMatrix, scale: 2)?.id,
            matrixHandle.id)
        XCTAssertEqual(
            atlas.fontHandle(for: differentSize, scale: 2)?.id,
            sizeHandle.id)
        let scaled = try XCTUnwrap(atlas.fontHandle(for: identity, scale: 3))
        XCTAssertNotEqual(scaled.id, primary.id)
        XCTAssertEqual(
            atlas.fontHandle(for: identity, scale: 3)?.id, scaled.id)

        let glyphA = try glyphID("A", font: font)
        let primaryEntry = try XCTUnwrap(
            atlas.entry(glyph: CGGlyph(glyphA), font: primary))
        let matrixEntry = try XCTUnwrap(
            atlas.entry(glyph: CGGlyph(glyphA), font: matrixHandle))
        XCTAssertNotEqual(primaryEntry, matrixEntry)
        XCTAssertEqual(atlas.cachedGlyphCount, 2)

        atlas.reset()
        XCTAssertEqual(atlas.cachedGlyphCount, 0)
        XCTAssertEqual(
            atlas.fontHandle(for: differentMatrix, scale: 2)?.id,
            matrixHandle.id,
            "font handles/IDs stay stable across atlas reset")
        XCTAssertEqual(
            atlas.fontHandle(for: identity, scale: 2)?.id, primary.id)
    }

    // Real variable font (KefaIII is installed on macOS): distinct captured
    // variation instances resolve/cache to distinct atlas handles/IDs.
    // Skips gracefully on hosts without KefaIII.
    func testAtlasKeysVariableFontVariationInstancesByFullIdentity() throws {
        let base = CTFontCreateWithName(
            "KefaIII-Regular" as CFString, 14, nil)
        guard (CTFontCopyPostScriptName(base) as String) == "KefaIII-Regular"
        else {
            throw XCTSkip("KefaIII variable font not installed")
        }
        let bold = CTFontCreateWithName("KefaIII-Bold" as CFString, 14, nil)
        guard (CTFontCopyPostScriptName(bold) as String) == "KefaIII-Bold"
        else {
            throw XCTSkip("KefaIII variable font not installed")
        }
        let axis = NSNumber(value: UInt32(0x7767_6874))  // "wght"
        let attributes: [String: Any] = [
            kCTFontVariationAttribute as String: [axis: NSNumber(value: 350.0)]
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(
            attributes as CFDictionary)
        let custom = CTFontCreateCopyWithAttributes(base, 14, nil, descriptor)

        let boldIdentity = GlyphFaceIdentity(font: bold)
        let customIdentity = GlyphFaceIdentity(font: custom)
        XCTAssertEqual(boldIdentity.variations.first?.axisIdentifier, axis.uint32Value)
        XCTAssertEqual(boldIdentity.variations.first?.value ?? .nan, 700, accuracy: 1e-5)
        XCTAssertEqual(customIdentity.variations.first?.axisIdentifier, axis.uint32Value)
        XCTAssertEqual(customIdentity.variations.first?.value ?? .nan, 350, accuracy: 1e-5)
        XCTAssertNotEqual(boldIdentity, customIdentity)

        let atlas = MetalEditorGlyphAtlas(device: nil)
        let boldHandle = try XCTUnwrap(
            atlas.fontHandle(for: boldIdentity, scale: 2))
        let customHandle = try XCTUnwrap(
            atlas.fontHandle(for: customIdentity, scale: 2))
        XCTAssertNotEqual(boldHandle.id, customHandle.id)
        XCTAssertEqual(
            atlas.fontHandle(for: boldIdentity, scale: 2)?.id, boldHandle.id)
        XCTAssertEqual(
            atlas.fontHandle(for: customIdentity, scale: 2)?.id, customHandle.id)
    }

    // Real engine CoreText per-face frame with primary + CJK/Devanagari
    // fallback faces: both primary and fallback glyphs emit vertices through
    // their own resolved face handles/entries; fallback PostScript names
    // differ from the Menlo primary.
    func testPerFaceCoreTextFrameEncodesPrimaryAndFallbackFaceGlyphs() throws {
        let primaryFont = monoFont(14)
        XCTAssertEqual(
            CTFontCopyPostScriptName(primaryFont) as String, "Menlo-Regular")
        let editor = Editor.fromText("a中bक्c")
        editor.setFontSize(14)
        editor.config.showGutter = false
        let viewport = Viewport(0, 1, 400)

        let result = editor.frameWithCoreTextResult(
            viewport, font: primaryFont, perFaceGlyphs: true)
        XCTAssertFalse(result.hasUnsupportedFallback)
        XCTAssertTrue(result.unsupportedFallbackSpans.isEmpty)
        let records = glyphRecords(in: result.frame)
        let primaryGlyphs = records.filter { $0.glyph.faceIdentity == nil }
        let fallbackGlyphs = records.filter { $0.glyph.faceIdentity != nil }
        XCTAssertFalse(primaryGlyphs.isEmpty)
        XCTAssertGreaterThanOrEqual(fallbackGlyphs.count, 3)
        let fallbackIdentities = Set(
            fallbackGlyphs.compactMap { $0.glyph.faceIdentity })
        XCTAssertGreaterThanOrEqual(
            fallbackIdentities.count, 2,
            "CJK and Devanagari fallback faces must be distinct")
        for identity in fallbackIdentities {
            XCTAssertNotEqual(identity.postScriptName, "Menlo-Regular")
            XCTAssertEqual(identity.pointSize, 14)
        }

        let scale: Float = 2
        let atlas = MetalEditorGlyphAtlas(device: nil)
        let primaryHandle = atlas.fontHandle(
            for: primaryFont, scale: CGFloat(scale))
        XCTAssertEqual(
            CTFontCopyPostScriptName(primaryHandle.font) as String,
            "Menlo-Regular")
        var fallbackHandles: [GlyphFaceIdentity: MetalEditorGlyphAtlas.FontHandle] = [:]
        for identity in fallbackIdentities {
            let handle = try XCTUnwrap(
                atlas.fontHandle(for: identity, scale: CGFloat(scale)))
            XCTAssertNotEqual(handle.id, primaryHandle.id)
            let name = CTFontCopyPostScriptName(handle.font) as String
            XCTAssertNotEqual(name, "Menlo-Regular")
            XCTAssertEqual(
                atlas.fontHandle(for: identity, scale: CGFloat(scale))?.id,
                handle.id)
            fallbackHandles[identity] = handle
        }

        let vertices = encodeVertices(
            frame: result.frame, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        let expected = expectedVertexCount(
            frame: result.frame, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        XCTAssertEqual(vertices.count, expected)
        XCTAssertGreaterThan(vertices.count, 0)

        var primaryEmitted = false
        var fallbackEmitted = false
        for record in records {
            guard record.glyph.glyphID <= UInt32(UInt16.max) else { continue }
            let handle: MetalEditorGlyphAtlas.FontHandle?
            if let identity = record.glyph.faceIdentity {
                handle = fallbackHandles[identity]
            } else {
                handle = primaryHandle
            }
            guard let handle,
                let entry = atlas.entry(
                    glyph: CGGlyph(record.glyph.glyphID), font: handle),
                !entry.isEmpty
            else { continue }
            let found = containsVertex(
                entry: entry, atlasSize: atlas.textureSize, in: vertices)
            XCTAssertTrue(
                found,
                "emitted vertices must reference the glyph's own face atlas entry")
            if record.glyph.faceIdentity == nil {
                primaryEmitted = primaryEmitted || found
            } else {
                fallbackEmitted = fallbackEmitted || found
            }
        }
        XCTAssertTrue(primaryEmitted)
        XCTAssertTrue(fallbackEmitted)
    }

    // Legacy/per-face withholding at vertex level: the legacy CoreText frame
    // omits fallback glyphs; per-face emits them and cites only fallback-face
    // atlas entries, never primary-font entries for those glyph ids.
    func testLegacyFrameWithholdsFallbackVerticesThatPerFaceFrameDraws() throws {
        let primaryFont = monoFont(14)
        let editor = Editor.fromText("a中bक्c")
        editor.setFontSize(14)
        editor.config.showGutter = false
        let viewport = Viewport(0, 1, 400)

        let legacy = editor.frameWithCoreTextResult(viewport, font: primaryFont)
        XCTAssertTrue(legacy.hasUnsupportedFallback)
        XCTAssertFalse(legacy.unsupportedFallbackSpans.isEmpty)
        let legacyRecords = glyphRecords(in: legacy.frame)
        XCTAssertFalse(legacyRecords.isEmpty)
        XCTAssertTrue(
            legacyRecords.allSatisfy { $0.glyph.faceIdentity == nil })

        let perFace = editor.frameWithCoreText(
            viewport, font: primaryFont, perFaceGlyphs: true)
        let perFaceRecords = glyphRecords(in: perFace)
        XCTAssertTrue(perFaceRecords.contains { $0.glyph.faceIdentity != nil })

        let scale: Float = 2
        let atlas = MetalEditorGlyphAtlas(device: nil)
        let primaryHandle = atlas.fontHandle(
            for: primaryFont, scale: CGFloat(scale))
        let legacyVertices = encodeVertices(
            frame: legacy.frame, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        let legacyExpected = expectedVertexCount(
            frame: legacy.frame, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        XCTAssertEqual(legacyVertices.count, legacyExpected)

        let perFaceVertices = encodeVertices(
            frame: perFace, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        let perFaceExpected = expectedVertexCount(
            frame: perFace, atlas: atlas, primaryHandle: primaryHandle,
            scale: scale)
        XCTAssertEqual(perFaceVertices.count, perFaceExpected)
        XCTAssertGreaterThan(perFaceVertices.count, legacyVertices.count)

        var fallbackVertexFound = false
        for record in perFaceRecords {
            guard let identity = record.glyph.faceIdentity,
                record.glyph.glyphID <= UInt32(UInt16.max),
                let handle = atlas.fontHandle(
                    for: identity, scale: CGFloat(scale)),
                let entry = atlas.entry(
                    glyph: CGGlyph(record.glyph.glyphID), font: handle),
                !entry.isEmpty
            else { continue }
            let inPerFace = containsVertex(
                entry: entry, atlasSize: atlas.textureSize, in: perFaceVertices)
            if inPerFace {
                fallbackVertexFound = true
                XCTAssertFalse(
                    containsVertex(
                        entry: entry, atlasSize: atlas.textureSize,
                        in: legacyVertices),
                    "legacy frame must not cite fallback-face entries")
            }
        }
        XCTAssertTrue(fallbackVertexFound)
    }

    // Unresolvable face identities return nil, cache the failure, and skip
    // glyphs without crashing or falling back to the primary font.
    func testUnresolvableFaceIdentityIsCachedSkippedAndNeverUsesPrimaryFont() throws {
        let primaryFont = monoFont(14)
        let glyphA = try glyphID("A", font: primaryFont)
        let missing = GlyphFaceIdentity(
            postScriptName: "Kestrel Definitely Missing Font", pointSize: 14)
        let atlas = MetalEditorGlyphAtlas(device: nil)
        let primaryHandle = atlas.fontHandle(for: primaryFont, scale: 2)
        let attemptsAfterPrimary = atlas.fontResolutionAttempts

        XCTAssertNil(atlas.fontHandle(for: missing, scale: 2))
        XCTAssertEqual(atlas.fontResolutionAttempts, attemptsAfterPrimary + 1)
        XCTAssertNil(atlas.fontHandle(for: missing, scale: 2))
        XCTAssertEqual(
            atlas.fontResolutionAttempts, attemptsAfterPrimary + 1,
            "cached missing identity must not re-resolve")

        let frame = EncodedFrame(primitives: [
            .glyphRun(
                x: 8, y: 24, rgba: 0xF8F8_F2FF,
                glyphs: [
                    KestrelRender.EncodedGlyph(glyphID: glyphA, dx: 0, dy: 0),
                    KestrelRender.EncodedGlyph(
                        glyphID: glyphA, dx: 12, dy: 0, faceIdentity: missing),
                    KestrelRender.EncodedGlyph(
                        glyphID: glyphA, dx: 24, dy: 0, faceIdentity: missing),
                ])
        ])
        let vertices = encodeVertices(
            frame: frame, atlas: atlas, primaryHandle: primaryHandle, scale: 2)
        XCTAssertEqual(
            vertices.count, 6,
            "only the primary glyph emits; unresolved fallback faces are skipped")
        XCTAssertEqual(
            atlas.fontResolutionAttempts, attemptsAfterPrimary + 1,
            "encoding repeated unresolved glyphs must reuse the cached failure")

        let onlyMissing = EncodedFrame(primitives: [
            .glyphRun(
                x: 0, y: 0, rgba: 0xFFFF_FFFF,
                glyphs: [
                    KestrelRender.EncodedGlyph(
                        glyphID: glyphA, dx: 0, dy: 0, faceIdentity: missing)
                ])
        ])
        XCTAssertTrue(
            encodeVertices(
                frame: onlyMissing, atlas: atlas, primaryHandle: primaryHandle,
                scale: 2
            ).isEmpty)

        atlas.reset()
        XCTAssertNil(atlas.fontHandle(for: missing, scale: 2))
        XCTAssertEqual(
            atlas.fontResolutionAttempts, attemptsAfterPrimary + 1,
            "atlas reset keeps cached resolution failures")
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

    func testScissorRectRejectsNonFiniteAndOutOfRangeInputsWithoutTrapping() {
        func scissor(
            x: Float = 0, y: Float = 0, w: Float = 10, h: Float = 10,
            targetWidth: Int = 32, targetHeight: Int = 32, scale: Float = 1
        ) -> MTLScissorRect? {
            MetalEditorRenderer.scissorRect(
                for: DamageRect(x: x, y: y, w: w, h: h),
                targetWidth: targetWidth, targetHeight: targetHeight, scale: scale)
        }

        // Non-finite coordinates/sizes/scales must return nil, never trap
        // in Float-to-Int conversion.
        assertScissor(scissor(x: .nan), nil)
        assertScissor(scissor(y: .nan), nil)
        assertScissor(scissor(w: .nan), nil)
        assertScissor(scissor(h: .nan), nil)
        assertScissor(scissor(x: .infinity), nil)
        assertScissor(scissor(y: -.infinity), nil)
        assertScissor(scissor(w: .infinity), nil)
        assertScissor(scissor(h: .infinity), nil)
        assertScissor(scissor(scale: .nan), nil)
        assertScissor(scissor(scale: .infinity), nil)
        assertScissor(scissor(scale: 0), nil)
        assertScissor(scissor(scale: -1), nil)

        // Invalid targets and negative sizes are rejected before conversion.
        assertScissor(scissor(targetWidth: 0), nil)
        assertScissor(scissor(targetHeight: 0), nil)
        assertScissor(scissor(w: -1), nil)
        assertScissor(scissor(h: -1), nil)

        // Huge finite values clamp or reject without overflowing Int.
        assertScissor(scissor(x: 1e30), nil)
        assertScissor(scissor(y: 1e30), nil)
        assertScissor(scissor(w: 1e30, h: 1e30), MTLScissorRect(x: 0, y: 0, width: 32, height: 32))
        assertScissor(
            scissor(x: -1e30, y: -1e30, w: 1e30, h: 1e30),
            MTLScissorRect(x: 0, y: 0, width: 32, height: 32))
        assertScissor(
            scissor(w: Float.greatestFiniteMagnitude, h: Float.greatestFiniteMagnitude),
            MTLScissorRect(x: 0, y: 0, width: 32, height: 32))

        // Fractional origins keep the legacy rounding/clamping behavior.
        assertScissor(
            scissor(x: 31.9, y: 31.9, w: 10, h: 10),
            MTLScissorRect(x: 31, y: 31, width: 1, height: 1))
        assertScissor(scissor(x: 32.0), nil)
        assertScissor(scissor(y: 32.0), nil)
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

    private func makeFakeDrawable(
        device: MTLDevice,
        width: Int,
        height: Int,
        fillRGBA: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? = nil
    ) throws -> FakeMetalDrawable {
        let texture = try makeTarget(device: device, width: width, height: height)
        if let fill = fillRGBA {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            for index in stride(from: 0, to: bytes.count, by: 4) {
                bytes[index] = fill.b
                bytes[index + 1] = fill.g
                bytes[index + 2] = fill.r
                bytes[index + 3] = fill.a
            }
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                    withBytes: base, bytesPerRow: width * 4)
            }
        }
        return FakeMetalDrawable(texture: texture, layer: CAMetalLayer())
    }

    /// Enqueues an empty command buffer after any prior renderer work and
    /// waits for it, draining the command queue without calling
    /// `waitUntilCompleted()` on the renderer's frame path.
    @discardableResult
    private func drainCommandQueue(
        _ renderer: MetalEditorRenderer,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
            XCTFail("no drain command buffer", file: file, line: line)
            return false
        }
        let done = expectation(description: "renderer queue drains")
        commandBuffer.addCompletedHandler { _ in done.fulfill() }
        commandBuffer.commit()
        guard XCTWaiter.wait(for: [done], timeout: timeout) == .completed else {
            XCTFail("renderer queue drain timed out", file: file, line: line)
            return false
        }
        return true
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

    // Per-face CoreText frame through both offscreen encode and live render:
    // legacy withholds fallback glyphs; per-face draws real fallback pixels
    // in fallback glyph cells, distinct from drawing those glyph ids through
    // the primary Menlo font.
    func testPerFaceFrameDrawsFallbackPixelsAndLiveRenderMatchesFace() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try XCTUnwrap(MetalEditorRenderer(device: device))
        let primaryFont = monoFont(14)
        let editor = Editor.fromText("a中bक्c")
        editor.setFontSize(14)
        editor.config.showGutter = false
        let viewport = Viewport(0, 1, 120)
        let perFaceFrame = editor.frameWithCoreText(
            viewport, font: primaryFont, perFaceGlyphs: true)
        let legacyFrame = editor.frameWithCoreText(
            viewport, font: primaryFont, perFaceGlyphs: false)
        let damage = try XCTUnwrap(perFaceFrame.damage.first)
        let scale: CGFloat = 2
        let width = max(1, Int((damage.w * Float(scale)).rounded(.up)))
        let height = max(1, Int((damage.h * Float(scale)).rounded(.up)))
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        // Offscreen encode path: legacy vs per-face, plus a synthetic frame
        // whose fallback glyph ids are forced through the primary font.
        let legacyTarget = try makeTarget(
            device: renderer.device, width: width, height: height)
        let primaryPaintedTarget = try makeTarget(
            device: renderer.device, width: width, height: height)
        guard
            renderDirectAndWait(
                renderer, frame: EncodedFrame(), into: legacyTarget,
                font: primaryFont, scale: scale, clearColor: clear),
            renderDirectAndWait(
                renderer, frame: legacyFrame, into: legacyTarget,
                font: primaryFont, scale: scale, clearColor: clear),
            renderDirectAndWait(
                renderer, frame: EncodedFrame(), into: primaryPaintedTarget,
                font: primaryFont, scale: scale, clearColor: clear)
        else { return }
        let primaryPaintedFrame = strippingFaceIdentities(from: perFaceFrame)
        guard
            renderDirectAndWait(
                renderer, frame: primaryPaintedFrame, into: primaryPaintedTarget,
                font: primaryFont, scale: scale, clearColor: clear)
        else { return }

        // Live render path (retained backing + blit) for the per-face frame.
        let drawable = try makeFakeDrawable(
            device: renderer.device, width: width, height: height)
        XCTAssertTrue(
            renderer.render(
                frame: perFaceFrame, to: drawable, font: primaryFont,
                scale: scale, clearColor: clear))
        XCTAssertTrue(renderer.lastRenderPresented)
        guard drainCommandQueue(renderer) else { return }

        let perFacePixels = readbackFull(drawable.texture)
        let legacyPixels = readbackFull(legacyTarget)
        let primaryPaintedPixels = readbackFull(primaryPaintedTarget)
        XCTAssertNotEqual(
            perFacePixels, legacyPixels,
            "per-face frame must paint fallback ink withheld by legacy")
        XCTAssertNotEqual(
            perFacePixels, primaryPaintedPixels,
            "fallback glyphs must not be painted through the primary font")

        let cells = fallbackGlyphCells(
            in: perFaceFrame, atlas: renderer.atlas, scale: Float(scale))
        XCTAssertFalse(cells.isEmpty)
        var inkDiffFromLegacy = 0
        var inkDiffFromPrimary = 0
        for cell in cells {
            inkDiffFromLegacy += differingPixelCount(
                perFacePixels, legacyPixels, in: cell.rect,
                textureWidth: width, textureHeight: height)
            inkDiffFromPrimary += differingPixelCount(
                perFacePixels, primaryPaintedPixels, in: cell.rect,
                textureWidth: width, textureHeight: height)
        }
        XCTAssertGreaterThan(
            inkDiffFromLegacy, 0,
            "fallback glyph cells must contain ink in the per-face render")
        XCTAssertGreaterThan(
            inkDiffFromPrimary, 0,
            "fallback glyph cells must render the fallback face, not primary glyph ids")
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
        // NOTE: `Editor.frameWithTheme` currently uses `MonospaceShaper`
        // (glyph ids are scalar/ASCII values) and `FontKey.monospace()`
        // independently of the renderer's CTFont. This pins direct-vs-KDL1
        // primitive parity and solid background/current-line/gutter/caret
        // coverage only; it is not meaningful CoreText text-shaping
        // coverage. Real glyph coverage lives in the CTFont-resolved glyph
        // tests above until the U0 shaper/font alignment lands.
        let renderer = try makeDirectRenderer()
        let ctFont = try font()
        let editor = Editor.fromText("fn main() {}\nsecond\n")
        let frame = editor.frameWithTheme(Viewport(0, 2, 400), theme: .default)
        let blob = try KestrelRender.encode(frame)
        let decoded = try KestrelRender.decode(blob)
        XCTAssertEqual(decoded, frame)
        XCTAssertTrue(
            frame.primitives.contains {
                if case .glyphRun = $0 { return true }
                return false
            }, "engine frame must include glyph runs")
        XCTAssertTrue(
            frame.primitives.contains {
                if case .caret = $0 { return true }
                return false
            }, "engine frame must include a caret")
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
        let pixelsA = readbackFull(targetA)
        let pixelsB = readbackFull(targetB)
        XCTAssertEqual(pixelsA, pixelsB)

        // Non-vacuous coverage: background, current-line, gutter background
        // and caret/foreground ink must all be present, and most of the
        // target must be painted rather than left at the clear colour.
        let pixelCount = width * height
        var background = 0
        var currentLine = 0
        var gutterBackground = 0
        var brightInk = 0
        var clearPixels = 0
        func near(_ v: Int, _ target: Int) -> Bool { abs(v - target) <= 8 }
        for index in stride(from: 0, to: pixelsA.count, by: 4) {
            let b = Int(pixelsA[index])
            let g = Int(pixelsA[index + 1])
            let r = Int(pixelsA[index + 2])
            if r == 0 && g == 0 && b == 0 { clearPixels += 1 }
            if near(r, 0x28) && near(g, 0x2A) && near(b, 0x36) {
                background += 1
            } else if near(r, 0x44) && near(g, 0x47) && near(b, 0x5A) {
                currentLine += 1
            } else if near(r, 0x21) && near(g, 0x22) && near(b, 0x2C) {
                gutterBackground += 1
            }
            if r > 180 && g > 180 && b > 180 { brightInk += 1 }
        }
        XCTAssertGreaterThan(background, 0, "theme background must be painted")
        XCTAssertGreaterThan(currentLine, 0, "current-line rect must be painted")
        XCTAssertGreaterThan(gutterBackground, 0, "gutter background must be painted")
        XCTAssertGreaterThan(brightInk, 0, "caret/foreground ink must be visible")
        XCTAssertLessThan(
            clearPixels, pixelCount / 4,
            "painted frame must cover the target, not leave it mostly cleared")
    }

    // MARK: - Renderer live path, retention, failure, backpressure

    func testDirectRendererReusesRenderPassDescriptorAcrossFrames() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 16, height: 16)
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let descriptor = renderer.renderPassDescriptorForTesting
        let frame = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 16, h: 16, rgba: 0xFF00_00FF)
        ])
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: target, font: ctFont, scale: 1, clearColor: clear)
        else { return }
        guard
            renderDirectAndWait(
                renderer, frame: frame, into: target, font: ctFont, scale: 1, clearColor: clear)
        else { return }
        XCTAssertTrue(renderer.renderPassDescriptorForTesting === descriptor)
    }

    func testDirectRendererSkipsFrameUnderBackpressureWithoutDeadlock() throws {
        let renderer = try makeDirectRenderer()
        let target = try makeTarget(device: renderer.device, width: 32, height: 32)
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let red = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF00_00FF)
        ])
        let green = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF_00FF)
        ])

        // Hold all three ring slots in flight by encoding without
        // committing the command buffers yet. A blocking renderer would
        // hang on the fourth encode; the direct renderer must drop it
        // immediately instead.
        let heldDone = expectation(description: "held frames complete")
        heldDone.expectedFulfillmentCount = MetalEditorRenderer.slotCount
        var held: [MTLCommandBuffer] = []
        for expectedSlot in 0..<MetalEditorRenderer.slotCount {
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            XCTAssertTrue(
                renderer.encode(
                    frame: red, into: target, on: buffer, font: ctFont,
                    scale: 1, clearColor: clear))
            XCTAssertEqual(renderer.lastRingSlot, expectedSlot)
            buffer.addCompletedHandler { _ in heldDone.fulfill() }
            held.append(buffer)
        }
        let previousSlot = renderer.lastRingSlot
        let previousVertexCount = renderer.lastVertexCount

        let dropped = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        XCTAssertFalse(
            renderer.encode(
                frame: green, into: target, on: dropped, font: ctFont,
                scale: 1, clearColor: clear),
            "frame must be dropped while every ring slot is in flight")
        XCTAssertTrue(renderer.didSkipFrameForBackpressure)
        XCTAssertEqual(renderer.lastRingSlot, previousSlot)
        XCTAssertEqual(renderer.lastVertexCount, previousVertexCount)

        // The live render path drops the frame without presenting or
        // attaching a stranded completion handler.
        let drawable = try makeFakeDrawable(device: renderer.device, width: 32, height: 32)
        XCTAssertFalse(
            renderer.render(
                frame: green, to: drawable, font: ctFont, scale: 1, clearColor: clear))
        XCTAssertTrue(renderer.didSkipFrameForBackpressure)
        XCTAssertFalse(renderer.lastRenderPresented)

        for buffer in held { buffer.commit() }
        XCTAssertEqual(XCTWaiter.wait(for: [heldDone], timeout: 20), .completed)
        guard drainCommandQueue(renderer) else { return }

        let fourthDone = expectation(description: "fourth frame completes")
        let fourth = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        XCTAssertTrue(
            renderer.encode(
                frame: green, into: target, on: fourth, font: ctFont,
                scale: 1, clearColor: clear))
        XCTAssertFalse(renderer.didSkipFrameForBackpressure)
        fourth.addCompletedHandler { _ in fourthDone.fulfill() }
        fourth.commit()
        XCTAssertEqual(XCTWaiter.wait(for: [fourthDone], timeout: 20), .completed)
    }

    func testDirectRendererLiveRenderBlitsRetainsBackingAndResizes() throws {
        let renderer = try makeDirectRenderer()
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let drawable = try makeFakeDrawable(
            device: renderer.device, width: 32, height: 32,
            fillRGBA: (255, 0, 255, 255))
        XCTAssertTrue(renderer.backingNeedsFullRedraw)

        let full = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF00_00FF)
        ])
        XCTAssertTrue(
            renderer.render(frame: full, to: drawable, font: ctFont, scale: 1, clearColor: clear))
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(renderer.backingNeedsFullRedraw)
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame)
        guard drainCommandQueue(renderer) else { return }
        XCTAssertEqual(pixel(in: drawable.texture, x: 16, y: 16).0, 255)

        // Retained partial redraw goes through the private backing texture
        // and blits into the next drawable.
        let partial = EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 16, h: 16)],
            primitives: [.rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF_00FF)])
        XCTAssertTrue(
            renderer.render(frame: partial, to: drawable, font: ctFont, scale: 1, clearColor: clear)
        )
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(renderer.backingNeedsFullRedraw)
        XCTAssertFalse(renderer.didUseFullRedrawLastFrame)
        guard drainCommandQueue(renderer) else { return }
        XCTAssertEqual(pixel(in: drawable.texture, x: 4, y: 4).1, 255)
        XCTAssertEqual(pixel(in: drawable.texture, x: 28, y: 28).0, 255)

        // A new drawable size recreates the backing texture and forces a
        // full redraw even though the frame carries partial damage; the
        // far corner must be painted rather than left stale/uninitialized.
        let resized = try makeFakeDrawable(
            device: renderer.device, width: 64, height: 64,
            fillRGBA: (255, 0, 255, 255))
        let damagedFullSize = EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 8, h: 8)],
            primitives: [.rect(x: 0, y: 0, w: 64, h: 64, rgba: 0x0000_FFFF)])
        XCTAssertTrue(
            renderer.render(
                frame: damagedFullSize, to: resized, font: ctFont, scale: 1, clearColor: clear))
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame)
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(renderer.backingNeedsFullRedraw)
        guard drainCommandQueue(renderer) else { return }
        XCTAssertEqual(pixel(in: resized.texture, x: 4, y: 4).2, 255)
        XCTAssertEqual(pixel(in: resized.texture, x: 60, y: 60).2, 255)
    }

    func testDirectRendererBlitFailureDoesNotPresentOrStrandRingSlot() throws {
        let renderer = try makeDirectRenderer()
        let ctFont = try font()
        let clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        let sentinel: (r: UInt8, g: UInt8, b: UInt8, a: UInt8) = (255, 0, 255, 255)
        let drawable = try makeFakeDrawable(
            device: renderer.device, width: 32, height: 32,
            fillRGBA: sentinel)
        let red = EncodedFrame(primitives: [
            .rect(x: 0, y: 0, w: 32, h: 32, rgba: 0xFF00_00FF)
        ])

        // Fail enough first frames to cycle every ring slot. Each failure
        // must return false, leave the drawable untouched, keep the
        // backing flagged for full redraw, and commit without presenting
        // so the slot completion handler cannot be stranded.
        renderer.simulateBlitEncoderFailureForTesting = true
        for _ in 0..<MetalEditorRenderer.slotCount {
            XCTAssertFalse(
                renderer.render(
                    frame: red, to: drawable, font: ctFont, scale: 1, clearColor: clear))
            XCTAssertFalse(renderer.lastRenderPresented)
            XCTAssertTrue(renderer.backingNeedsFullRedraw)
            guard drainCommandQueue(renderer) else { return }
            let p = pixel(in: drawable.texture, x: 16, y: 16)
            XCTAssertEqual(p.0, Int(sentinel.r))
            XCTAssertEqual(p.1, Int(sentinel.g))
            XCTAssertEqual(p.2, Int(sentinel.b))
            XCTAssertEqual(p.3, Int(sentinel.a))
        }

        // With all slots released, the next successful render acquires the
        // ring again and presents the first frame as a full redraw.
        renderer.simulateBlitEncoderFailureForTesting = false
        XCTAssertTrue(
            renderer.render(frame: red, to: drawable, font: ctFont, scale: 1, clearColor: clear))
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(renderer.backingNeedsFullRedraw)
        XCTAssertEqual(renderer.lastRingSlot, 0)
        guard drainCommandQueue(renderer) else { return }
        XCTAssertEqual(pixel(in: drawable.texture, x: 16, y: 16).0, 255)

        // A blit failure after retained content was already valid must not
        // present the failed partial frame, and must force the next frame
        // to full-redraw the backing.
        let partial = EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 16, h: 16)],
            primitives: [.rect(x: 0, y: 0, w: 32, h: 32, rgba: 0x00FF_00FF)])
        renderer.simulateBlitEncoderFailureForTesting = true
        XCTAssertFalse(
            renderer.render(frame: partial, to: drawable, font: ctFont, scale: 1, clearColor: clear)
        )
        XCTAssertFalse(renderer.lastRenderPresented)
        XCTAssertTrue(renderer.backingNeedsFullRedraw)
        guard drainCommandQueue(renderer) else { return }
        XCTAssertEqual(
            pixel(in: drawable.texture, x: 28, y: 28).0, 255,
            "failed blit must not modify the drawable")

        renderer.simulateBlitEncoderFailureForTesting = false
        XCTAssertTrue(
            renderer.render(frame: partial, to: drawable, font: ctFont, scale: 1, clearColor: clear)
        )
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame)
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(renderer.backingNeedsFullRedraw)
        guard drainCommandQueue(renderer) else { return }
        let corner = pixel(in: drawable.texture, x: 28, y: 28)
        XCTAssertEqual(corner.1, 255, "recovered frame must full-redraw, not stay clipped")
        XCTAssertEqual(corner.0, 0)
    }
}

/// Minimal CAMetalDrawable stand-in for live render/blit tests: vends a
/// shared texture we can read back and records whether Metal presented it.
///
/// Metal's `-[_MTLCommandBuffer presentDrawable:]` also sends the private
/// `addPresentScheduledHandler:` selector to the drawable. A real
/// CAMetalDrawable invokes that block to complete presentation scheduling;
/// this test double mirrors it by invoking the block with no arguments
/// (test-only: no production code calls the private selector).
private final class FakeMetalDrawable: NSObject, CAMetalDrawable {
    let texture: MTLTexture
    let layer: CAMetalLayer
    private(set) var presentCallCount = 0
    var presentedTime: CFTimeInterval = 0
    var drawableID: Int = 0

    init(texture: MTLTexture, layer: CAMetalLayer) {
        self.texture = texture
        self.layer = layer
    }

    func present() {
        presentCallCount += 1
    }

    func present(at presentationTime: CFTimeInterval) {
        presentCallCount += 1
    }

    func present(afterMinimumDuration duration: CFTimeInterval) {
        presentCallCount += 1
    }

    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) {}

    @objc(addPresentScheduledHandler:)
    func addPresentScheduledHandler(_ handler: Any) {
        let block = unsafeBitCast(
            handler as AnyObject,
            to: (@convention(block) () -> Void).self)
        block()
    }
}
