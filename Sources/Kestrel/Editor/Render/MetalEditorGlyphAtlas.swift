import CoreGraphics
import CoreText
import Foundation
import Metal

/// Glyph coverage atlas for the direct-frame Metal editor renderer
/// (architecture §6.1).
///
/// Differences from the legacy `GlyphAtlas`:
/// - Entries are keyed by a small `(fontID, glyph)` pair. The font's
///   PostScript name is resolved once per font/scale handle, never per
///   glyph lookup or per frame while the font is unchanged.
/// - The shelf packer/rasterizer are the same algorithms as the legacy
///   atlas so the direct frame path produces identical glyph geometry
///   and pixels during the migration (pinned by parity tests).
///
/// Known production-cutover follow-ups (NOT solved in this slice):
/// - The atlas is a `.shared` `MTLTexture` uploaded through
///   `Texture.replace` with no explicit cross-command-buffer GPU
///   synchronization or version fencing; the caller/frame cadence is
///   assumed serialized on the main thread.
/// - It is a single page: when full, `reset()` zeroes the texture and
///   clears the cache wholesale. Quads already emitted earlier in the
///   same frame can then sample reset/overwritten texels; cutover needs
///   multi-page/LRU eviction or reset invalidation + rebuild of the
///   current frame's glyphs.
/// - Rasterization still goes through the path-based `GlyphRasterizer`
///   (per-miss `CGPath`, bitmap arrays, context and row copy); a
///   reusable `CTFontDrawGlyphs` coverage context is still pending.
/// - Font identity is PostScript name + point size bits + scale bits
///   only, not full CTFont descriptor/traits/variations/matrix or the
///   per-glyph fallback font identity.
///
/// The atlas is main-thread owned like the editor view; it is not
/// synchronized.
final class MetalEditorGlyphAtlas {
    /// A resolved font/scale pair. Obtained once per frame through
    /// `fontHandle(for:scale:)` and passed through vertex encoding so
    /// the glyph loop never touches CoreText font metadata or strings.
    struct FontHandle {
        let id: Int
        let font: CTFont
        /// Display scale already sanitized to at least 1.
        let scale: CGFloat
    }

    typealias Entry = GlyphAtlasEntry

    let textureSize: Int
    private(set) var texture: MTLTexture?
    private let device: MTLDevice?
    private var packer: GlyphShelfPacker
    private var cache: [EntryKey: Entry] = [:]

    private struct FontKey: Hashable {
        let postScriptName: String
        let pointSizeBits: UInt32
        let scaleBits: UInt32
    }

    private struct EntryKey: Hashable {
        let fontID: Int
        let glyph: CGGlyph
    }

    private var fontIDs: [FontKey: Int] = [:]
    private var nextFontID = 1
    private var lastFontHandle: FontHandle?

    init(device: MTLDevice?, textureSize: Int = 2048) {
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

    /// Number of cached glyph entries (including cached empty glyphs).
    var cachedGlyphCount: Int { cache.count }

    /// Drops every cached glyph and zeroes the texture. Used on font
    /// changes or when the atlas fills.
    func reset() {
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

    /// Resolves the stable handle for `font` at `scale`. The only
    /// path that calls `CTFontCopyPostScriptName`; repeated frames with
    /// the same font hit the one-entry cache.
    func fontHandle(for font: CTFont, scale: CGFloat) -> FontHandle {
        let sanitizedScale = max(1, scale)
        if let last = lastFontHandle, last.scale == sanitizedScale,
            CFEqual(last.font, font)
        {
            return last
        }
        let size = Float(CTFontGetSize(font))
        let key = FontKey(
            postScriptName: CTFontCopyPostScriptName(font) as String,
            pointSizeBits: size.bitPattern,
            scaleBits: Float(sanitizedScale).bitPattern)
        let id: Int
        if let existing = fontIDs[key] {
            id = existing
        } else {
            id = nextFontID
            nextFontID += 1
            fontIDs[key] = id
        }
        let handle = FontHandle(id: id, font: font, scale: sanitizedScale)
        lastFontHandle = handle
        return handle
    }

    /// Atlas entry for `glyph`, rasterizing and uploading on a miss.
    /// Returns nil only for a glyph id outside the CGGlyph range (the
    /// renderer guards this before calling). Path-less glyphs return a
    /// zero-size entry so callers skip them without re-rasterizing.
    func entry(glyph: CGGlyph, font: FontHandle) -> Entry? {
        let key = EntryKey(fontID: font.id, glyph: glyph)
        if let cached = cache[key] { return cached }

        let raster = GlyphRasterizer.rasterize(glyph: glyph, font: font.font, scale: font.scale)
        guard let raster else {
            let empty = Entry(
                x: 0, y: 0, width: 1, height: 1,
                offsetX: 0, topAboveBaseline: 0,
                widthPoints: 0, heightPoints: 0)
            cache[key] = empty
            return empty
        }

        guard let origin = packer.insert(width: raster.width, height: raster.height) else {
            reset()
            guard let retry = packer.insert(width: raster.width, height: raster.height) else {
                let empty = Entry(
                    x: 0, y: 0, width: 1, height: 1,
                    offsetX: 0, topAboveBaseline: 0,
                    widthPoints: 0, heightPoints: 0)
                cache[key] = empty
                return empty
            }
            return upload(raster, at: retry, key: key)
        }
        return upload(raster, at: origin, key: key)
    }

    private func upload(
        _ raster: GlyphRaster, at origin: (x: Int, y: Int),
        key: EntryKey
    ) -> Entry? {
        if let texture {
            raster.alpha.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    texture.replace(
                        region: MTLRegionMake2D(origin.x, origin.y, raster.width, raster.height),
                        mipmapLevel: 0, withBytes: base, bytesPerRow: raster.width)
                }
            }
        }
        let entry = Entry(
            x: origin.x, y: origin.y, width: raster.width, height: raster.height,
            offsetX: raster.bounds.minX,
            topAboveBaseline: raster.bounds.maxY,
            widthPoints: raster.bounds.width,
            heightPoints: raster.bounds.height)
        cache[key] = entry
        return entry
    }
}
