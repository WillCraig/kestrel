import CoreGraphics
import CoreText
import Foundation
import Metal

/// Where one glyph landed in the atlas texture (pixels) plus its
/// geometry relative to the glyph origin (points, origin at the
/// baseline, x right, y up — matching CoreText).
public struct GlyphAtlasEntry: Equatable {
    /// Pixel rect inside the atlas texture.
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    /// Left bearing in points: destination x = glyphX + offsetX.
    public var offsetX: CGFloat
    /// Top of the glyph above the baseline, in points:
    /// destination top (y-down) = baselineY − topAboveBaseline.
    public var topAboveBaseline: CGFloat
    /// Ink size in points (0 for space and other path-less glyphs).
    public var widthPoints: CGFloat
    public var heightPoints: CGFloat

    public init(x: Int, y: Int, width: Int, height: Int, offsetX: CGFloat,
                topAboveBaseline: CGFloat, widthPoints: CGFloat, heightPoints: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.offsetX = offsetX
        self.topAboveBaseline = topAboveBaseline
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
    }

    public var isEmpty: Bool { widthPoints <= 0 || heightPoints <= 0 }
}

/// Shelf packer for the glyph atlas. Pure and allocation-free after
/// init, so its placement policy is unit-testable without a Metal
/// device. Each insertion reserves `width + 1` × `height + 1` pixels
/// (a 1px gutter keeps neighbouring glyphs' texels apart) and
/// returns the top-left corner of the usable rect.
public struct GlyphShelfPacker: Equatable {
    public var width: Int
    public var height: Int
    private var cursorX = 0
    private var cursorY = 0
    private var rowHeight = 0

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public mutating func reset() {
        cursorX = 0
        cursorY = 0
        rowHeight = 0
    }

    /// Reserves space for a `w`×`h` glyph; nil when it does not fit in
    /// the remaining atlas (callers reset-and-retry or evict).
    public mutating func insert(width w: Int, height h: Int) -> (x: Int, y: Int)? {
        guard w > 0, h > 0, w <= width, h <= height else { return nil }
        if cursorX + w > width {
            cursorX = 0
            cursorY += rowHeight
            rowHeight = 0
        }
        guard cursorY + h <= height else { return nil }
        let origin = (cursorX, cursorY)
        cursorX += w + 1
        rowHeight = max(rowHeight, h + 1)
        return origin
    }
}

/// A rasterized glyph: coverage bytes in row-major order with row 0 at
/// the top, plus the path bounds it came from.
public struct GlyphRaster: Equatable {
    public var width: Int
    public var height: Int
    public var alpha: [UInt8]
    /// Path bounding box in points (y up, origin at the baseline).
    public var bounds: CGRect

    public init(width: Int, height: Int, alpha: [UInt8], bounds: CGRect) {
        self.width = width
        self.height = height
        self.alpha = alpha
        self.bounds = bounds
    }
}

/// CoreText glyph rasterizer: draws a glyph's `CGPath` into a
/// `width`×`height` coverage bitmap supersampled by `scale` (the
/// display scale, so atlas texels match device pixels at 2×–3×).
/// The renderer (issue #97) draws each bitmap 1:1 — quad size
/// bitmapPixels/scale points, origin snapped to the pixel grid —
/// so no resampling stands between these texels and the screen.
///
/// The returned buffer is top-row-first: row 0 is the top of the
/// glyph. The bitmap context is flipped (y down) and rows are then
/// copied in buffer order, which is top-first for a flipped context.
public enum GlyphRasterizer {
    /// Rasterizes `glyph` from `font` at `scale`. Returns nil for
    /// glyphs with no outline (space, soft hyphen, …).
    public static func rasterize(glyph: CGGlyph, font: CTFont, scale: CGFloat) -> GlyphRaster? {
        guard let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return nil }
        let bounds = path.boundingBox
        guard !bounds.isEmpty, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = max(1, scale)
        let width = max(1, Int(ceil(bounds.width * scale)))
        let height = max(1, Int(ceil(bounds.height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceGray()
        // Own the bitmap buffer so the row stride is exactly `width`:
        // a context-allocated buffer may pad rows, which would shear
        // the glyph when read back with a tight stride.
        var alpha = [UInt8](repeating: 0, count: width * height)
        let contextCreated = alpha.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }

            context.setFillColor(gray: 1, alpha: 1)
            // Flip to y-down user space so buffer row 0 is the glyph top,
            // then map glyph points (min corner at 0,0) into pixels.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -bounds.minX * scale, y: -bounds.minY * scale)
            context.scaleBy(x: scale, y: scale)
            context.addPath(path)
            context.drawPath(using: .fill)
            return true
        }
        guard contextCreated else { return nil }
        // A flipped bitmap context still lays its buffer out bottom-up
        // (row 0 = device bottom), so reverse the rows to deliver the
        // documented top-row-first coverage.
        var topFirst = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let sourceRow = (height - 1 - row) * width
            topFirst.withUnsafeMutableBufferPointer { dest in
                dest.baseAddress?.advanced(by: row * width)
                    .update(from: alpha.withUnsafeBufferPointer { $0.baseAddress!.advanced(by: sourceRow) },
                            count: width)
            }
        }
        return GlyphRaster(width: width, height: height, alpha: topFirst, bounds: bounds)
    }
}

/// `MTLTexture`-backed glyph atlas: shelf-packed `R8Unorm` coverage
/// texture fed by `GlyphRasterizer`, cached per (font, glyph, scale).
///
/// When the atlas fills, it resets wholesale (texture zeroed, cache
/// cleared) and glyphs re-rasterize on next use — a visible frame is
/// at most a few hundred glyphs, so a reset costs one repaint, never
/// a mid-frame failure. Not thread-safe: the editor view uses it on
/// the main thread, per kestrel-core's foreground contract.
public final class GlyphAtlas {
    public let textureSize: Int
    public private(set) var texture: MTLTexture?
    private let device: MTLDevice?
    private var packer: GlyphShelfPacker
    private var cache: [Key: GlyphAtlasEntry] = [:]

    private struct Key: Hashable {
        var glyph: UInt32
        var fontName: String
        var pointSize: Int
        var scaleTimes100: Int
    }

    public init(device: MTLDevice?, textureSize: Int = 2048) {
        self.device = device
        self.textureSize = textureSize
        self.packer = GlyphShelfPacker(width: textureSize, height: textureSize)
        if let device {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm, width: textureSize, height: textureSize,
                mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            self.texture = device.makeTexture(descriptor: descriptor)
        }
    }

    /// Number of cached glyphs (tests/telemetry).
    public var cachedGlyphCount: Int { cache.count }

    /// Drops every cached glyph and zeroes the texture.
    public func reset() {
        packer.reset()
        cache.removeAll(keepingCapacity: true)
        if let texture {
            let zeros = [UInt8](repeating: 0, count: textureSize * textureSize)
            zeros.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    texture.replace(
                        region: MTLRegionMake2D(0, 0, textureSize, textureSize),
                        mipmapLevel: 0, withBytes: base, bytesPerRow: textureSize)
                }
            }
        }
    }

    /// Atlas entry for `glyph`, rasterizing and uploading on a cache
    /// miss. Returns nil only when no texture exists (no Metal
    /// device); path-less glyphs return a zero-size entry.
    public func entry(glyph: CGGlyph, font: CTFont, scale: CGFloat) -> GlyphAtlasEntry? {
        let key = Key(
            glyph: UInt32(glyph),
            fontName: CTFontCopyPostScriptName(font) as String,
            pointSize: Int(CTFontGetSize(font) * 10),
            scaleTimes100: Int(scale * 100)
        )
        if let cached = cache[key] { return cached }

        let raster = GlyphRasterizer.rasterize(glyph: glyph, font: font, scale: scale)
        guard let raster else {
            // Space & friends: 1×1 transparent texel at the origin.
            let empty = GlyphAtlasEntry(x: 0, y: 0, width: 1, height: 1,
                                        offsetX: 0, topAboveBaseline: 0,
                                        widthPoints: 0, heightPoints: 0)
            cache[key] = empty
            return empty
        }

        guard let origin = packer.insert(width: raster.width, height: raster.height) else {
            reset()
            // A single glyph larger than the atlas is dropped (returns
            // empty) rather than trapping — it cannot occur for editor
            // font sizes against a 2048² atlas.
            guard let retry = packer.insert(width: raster.width, height: raster.height) else {
                let empty = GlyphAtlasEntry(x: 0, y: 0, width: 1, height: 1,
                                            offsetX: 0, topAboveBaseline: 0,
                                            widthPoints: 0, heightPoints: 0)
                cache[key] = empty
                return empty
            }
            return upload(raster, at: retry, key: key, scale: scale)
        }
        return upload(raster, at: origin, key: key, scale: scale)
    }

    private func upload(_ raster: GlyphRaster, at origin: (x: Int, y: Int),
                        key: Key, scale: CGFloat) -> GlyphAtlasEntry? {
        if let texture {
            raster.alpha.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    texture.replace(
                        region: MTLRegionMake2D(origin.x, origin.y, raster.width, raster.height),
                        mipmapLevel: 0, withBytes: base, bytesPerRow: raster.width)
                }
            }
        }
        let entry = GlyphAtlasEntry(
            x: origin.x, y: origin.y, width: raster.width, height: raster.height,
            offsetX: raster.bounds.minX,
            topAboveBaseline: raster.bounds.maxY,
            widthPoints: raster.bounds.width,
            heightPoints: raster.bounds.height
        )
        cache[key] = entry
        return entry
    }
}
