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
    /// Array-texture slice (page) holding this glyph in the direct
    /// renderer's atlas. Legacy single-page atlases leave this 0.
    public var pageIndex: Int
    /// True when the glyph is a color/bitmap glyph whose RGBA texels
    /// are drawn as-is instead of tinted with the foreground color.
    public var isColor: Bool

    public init(x: Int, y: Int, width: Int, height: Int, offsetX: CGFloat,
                topAboveBaseline: CGFloat, widthPoints: CGFloat, heightPoints: CGFloat,
                pageIndex: Int = 0, isColor: Bool = false) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.offsetX = offsetX
        self.topAboveBaseline = topAboveBaseline
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.pageIndex = pageIndex
        self.isColor = isColor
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
/// the top, plus the bounds it came from. Color/bitmap glyphs (emoji)
/// carry straight (non-premultiplied) RGBA bytes in `rgba`; alpha glyphs
/// leave `rgba` nil and use `alpha`.
public struct GlyphRaster: Equatable {
    public var width: Int
    public var height: Int
    public var alpha: [UInt8]
    /// Straight RGBA bytes (4 per pixel, row-major, top first) for color
    /// / bitmap glyphs. Nil for coverage-only glyphs.
    public var rgba: [UInt8]?
    /// Glyph bounds in points (y up, origin at the baseline).
    public var bounds: CGRect

    public var isColor: Bool { rgba != nil }

    public init(
        width: Int, height: Int, alpha: [UInt8], bounds: CGRect,
        rgba: [UInt8]? = nil
    ) {
        self.width = width
        self.height = height
        self.alpha = alpha
        self.rgba = rgba
        self.bounds = bounds
    }
}

/// CoreText glyph rasterizer: draws glyphs with `CTFontDrawGlyphs` into
/// a reusable scratch bitmap context instead of building a `CGPath` and
/// a fresh bitmap context per glyph.
///
/// One grayscale coverage context and (lazily) one RGBA color context
/// are kept and grown to the largest glyph seen; per-glyph draws clear
/// only the top `height` rows, save/restore the graphics state, and
/// extract a tightly packed top-row-first buffer. Subpixel positioning
/// is enabled (and quantization disabled) so the glyph rasterizer stays
/// within a couple of 8-bit coverage levels of the old path-fill
/// rasterizer (pinned by parity tests in `RenderLogicTests`).
///
/// The renderer (issue #97) draws each bitmap 1:1 — quad size
/// bitmapPixels/scale points, origin snapped to the pixel grid — so no
/// resampling stands between these texels and the screen.
public final class GlyphRasterizer {
    /// Reusable scratch bitmap for one pixel format. The bitmap is
    /// allocated at a power-of-two square capacity and only recreated
    /// when a glyph exceeds the current capacity.
    private final class ScratchBitmap {
        let isColor: Bool
        private(set) var dimension = 0
        private var data: UnsafeMutablePointer<UInt8>?
        private var context: CGContext?
        private let colorSpace: CGColorSpace
        private let bitmapInfo: UInt32
        private let bytesPerPixel: Int

        init(isColor: Bool) {
            self.isColor = isColor
            if isColor {
                self.colorSpace = CGColorSpaceCreateDeviceRGB()
                self.bitmapInfo =
                    CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
                self.bytesPerPixel = 4
            } else {
                self.colorSpace = CGColorSpaceCreateDeviceGray()
                self.bitmapInfo = CGImageAlphaInfo.none.rawValue
                self.bytesPerPixel = 1
            }
        }

        deinit {
            context = nil
            data?.deallocate()
        }

        private var bytesPerRow: Int { dimension * bytesPerPixel }

        func ensureCapacity(for required: Int) {
            if context != nil && dimension >= required { return }
            var capacity = max(64, dimension)
            while capacity < required {
                capacity *= 2
            }
            context = nil
            data?.deallocate()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(
                capacity: capacity * capacity * bytesPerPixel)
            buffer.initialize(repeating: 0, count: capacity * capacity * bytesPerPixel)
            guard
                let created = CGContext(
                    data: buffer, width: capacity, height: capacity,
                    bitsPerComponent: 8, bytesPerRow: capacity * bytesPerPixel,
                    space: colorSpace, bitmapInfo: bitmapInfo)
            else {
                buffer.deallocate()
                data = nil
                dimension = 0
                return
            }
            created.setShouldAntialias(true)
            created.setAllowsAntialiasing(true)
            created.setShouldSmoothFonts(false)
            created.setAllowsFontSmoothing(false)
            // Subpixel positioning keeps CTFontDrawGlyphs aligned with
            // the path-fill rasterizer's exact outlines; quantization
            // snaps stems and adds visible weight drift.
            created.setShouldSubpixelPositionFonts(true)
            created.setAllowsFontSubpixelPositioning(true)
            created.setShouldSubpixelQuantizeFonts(false)
            created.setAllowsFontSubpixelQuantization(false)
            if isColor {
                created.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            } else {
                created.setFillColor(gray: 1, alpha: 1)
            }
            created.textMatrix = .identity
            data = buffer
            context = created
            dimension = capacity
        }

        /// Draws `glyph` into the top-left `width`×`height` pixels of the
        /// scratch bitmap. Row 0 of the bitmap is the glyph's top row.
        func draw(
            glyph: CGGlyph, font: CTFont, bounds: CGRect, width: Int, height: Int,
            scale: CGFloat
        ) {
            ensureCapacity(for: max(width, height))
            guard let context = self.context, let data = self.data else { return }
            let rowBytes = bytesPerRow
            // Only the top `height` rows can be read back; clear them
            // completely so stale pixels from a larger previous glyph
            // never leak into the new glyph's transparent margins.
            memset(data, 0, height * rowBytes)
            context.saveGState()
            context.translateBy(
                x: -bounds.minX * scale,
                y: CGFloat(dimension - height) - bounds.minY * scale)
            context.scaleBy(x: scale, y: scale)
            context.textMatrix = .identity
            var glyph = glyph
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &glyph, &position, 1, context)
            context.restoreGState()
        }

        func extractCoverage(width: Int, height: Int) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: width * height)
            guard let data = self.data else { return out }
            let stride = bytesPerRow
            out.withUnsafeMutableBufferPointer { destination in
                guard let base = destination.baseAddress else { return }
                for row in 0..<height {
                    base.advanced(by: row * width).update(
                        from: data.advanced(by: row * stride), count: width)
                }
            }
            return out
        }

        func extractRGBA(width: Int, height: Int) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: width * height * 4)
            guard let data = self.data else { return out }
            let stride = bytesPerRow
            let rowBytes = width * 4
            out.withUnsafeMutableBufferPointer { destination in
                guard let base = destination.baseAddress else { return }
                for row in 0..<height {
                    memcpy(
                        base.advanced(by: row * rowBytes),
                        data.advanced(by: row * stride), rowBytes)
                }
            }
            return out
        }
    }

    private let coverage = ScratchBitmap(isColor: false)
    private let color = ScratchBitmap(isColor: true)

    public init() {}

    /// Shared instance backing the static `rasterize` convenience API.
    public static let shared = GlyphRasterizer()

    private struct Metrics {
        var bounds: CGRect
        var width: Int
        var height: Int
    }

    private func metrics(
        glyph: CGGlyph, font: CTFont, scale: CGFloat
    ) -> Metrics? {
        var glyph = glyph
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &bounds, 1)
        guard bounds.width.isFinite, bounds.height.isFinite, !bounds.isEmpty,
            bounds.width > 0, bounds.height > 0
        else { return nil }
        let sanitizedScale = scale.isFinite ? max(1, scale) : 1
        let scaledWidth = ceil(bounds.width * sanitizedScale)
        let scaledHeight = ceil(bounds.height * sanitizedScale)
        guard scaledWidth.isFinite, scaledHeight.isFinite,
            scaledWidth >= 1, scaledHeight >= 1,
            scaledWidth <= 16_384, scaledHeight <= 16_384
        else { return nil }
        return Metrics(
            bounds: bounds, width: Int(scaledWidth), height: Int(scaledHeight))
    }

    /// True when `font` supplies color/bitmap glyphs (for example Apple
    /// Color Emoji), which must be rasterized as RGBA rather than tinted
    /// coverage.
    public static func hasColorGlyphs(font: CTFont) -> Bool {
        CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
    }

    /// Rasterizes `glyph` from `font` at `scale` into coverage bytes.
    /// Returns nil for glyphs with no ink bounds (space, soft hyphen, …).
    public func rasterizeAlpha(
        glyph: CGGlyph, font: CTFont, scale: CGFloat
    ) -> GlyphRaster? {
        guard let metrics = metrics(glyph: glyph, font: font, scale: scale) else {
            return nil
        }
        let sanitizedScale = scale.isFinite ? max(1, scale) : 1
        coverage.draw(
            glyph: glyph, font: font, bounds: metrics.bounds,
            width: metrics.width, height: metrics.height, scale: sanitizedScale)
        let alpha = coverage.extractCoverage(
            width: metrics.width, height: metrics.height)
        return GlyphRaster(
            width: metrics.width, height: metrics.height, alpha: alpha,
            bounds: metrics.bounds)
    }

    /// Rasterizes a color/bitmap glyph (for example a color emoji) into
    /// straight RGBA bytes. Returns nil when the font has no color
    /// glyphs or the glyph has no ink bounds.
    public func rasterizeColorGlyph(
        glyph: CGGlyph, font: CTFont, scale: CGFloat
    ) -> GlyphRaster? {
        guard Self.hasColorGlyphs(font: font),
            let metrics = metrics(glyph: glyph, font: font, scale: scale)
        else { return nil }
        let sanitizedScale = scale.isFinite ? max(1, scale) : 1
        color.draw(
            glyph: glyph, font: font, bounds: metrics.bounds,
            width: metrics.width, height: metrics.height, scale: sanitizedScale)
        let premultiplied = color.extractRGBA(
            width: metrics.width, height: metrics.height)
        // CoreGraphics renders into a premultiplied-last context. The
        // atlas stores straight RGBA so the shader can apply the
        // foreground alpha / standard source-alpha blend once.
        var straight = premultiplied
        for index in stride(from: 0, to: straight.count, by: 4) {
            let alpha = Int(straight[index + 3])
            guard alpha > 0, alpha < 255 else { continue }
            let r = (Int(straight[index]) * 255 + alpha / 2) / alpha
            let g = (Int(straight[index + 1]) * 255 + alpha / 2) / alpha
            let b = (Int(straight[index + 2]) * 255 + alpha / 2) / alpha
            straight[index] = UInt8(min(255, r))
            straight[index + 1] = UInt8(min(255, g))
            straight[index + 2] = UInt8(min(255, b))
        }
        return GlyphRaster(
            width: metrics.width, height: metrics.height, alpha: [],
            bounds: metrics.bounds, rgba: straight)
    }

    /// Backwards-compatible coverage rasterization entry point used by
    /// tests and legacy callers.
    public static func rasterize(
        glyph: CGGlyph, font: CTFont, scale: CGFloat
    ) -> GlyphRaster? {
        shared.rasterizeAlpha(glyph: glyph, font: font, scale: scale)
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
    private let rasterizer = GlyphRasterizer()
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

        let raster = rasterizer.rasterizeAlpha(glyph: glyph, font: font, scale: scale)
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
