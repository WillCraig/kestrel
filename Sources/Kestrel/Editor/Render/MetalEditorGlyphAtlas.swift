import CoreGraphics
import CoreText
import Foundation
import KestrelText
import Metal

/// Glyph coverage atlas for the direct-frame Metal editor renderer
/// (architecture §6.1).
///
/// Differences from the legacy `GlyphAtlas`:
/// - Entries are keyed by a small `(fontID, glyph)` pair. Font handles are
///   cached by the full `GlyphFaceIdentity` (PostScript name, sanitized
///   point size, symbolic traits, matrix, variation axes/values) plus
///   display scale bits, so primary and fallback faces never share an
///   entry and the PostScript name is resolved once per face/scale handle.
/// - Per-glyph fallback identities resolve through
///   `GlyphFaceIdentity.resolvedFont()` and are cached; failed
///   resolutions are cached too so repeated unsupported faces are skipped
///   without re-resolving them for every glyph (and never painted through
///   the primary font).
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
///
/// The atlas is main-thread owned like the editor view; it is not
/// synchronized.
final class MetalEditorGlyphAtlas {
    /// A resolved font/scale pair. Obtained once per frame for the
    /// primary font and once per distinct face identity/scale for
    /// fallback glyphs through `fontHandle(for:scale:)`, then passed
    /// through vertex encoding so the glyph loop never touches CoreText
    /// font metadata or strings.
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
        let identity: GlyphFaceIdentity
        let scaleBits: UInt32
    }

    private struct EntryKey: Hashable {
        let fontID: Int
        let glyph: CGGlyph
    }

    private var fontIDs: [FontKey: Int] = [:]
    private var fontHandles: [FontKey: FontHandle] = [:]
    /// Identities/scales whose `resolvedFont()` failed. Cached so
    /// repeated missing/unresolvable faces return nil without retrying
    /// CoreText resolution for every glyph.
    private var failedFontKeys: Set<FontKey> = []
    private var nextFontID = 1
    private var lastFontHandle: FontHandle?

    /// Number of actual `GlyphFaceIdentity.resolvedFont()` calls made by
    /// the atlas (tests/telemetry). Cached successes and cached failures
    /// do not increment it.
    private(set) var fontResolutionAttempts = 0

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
    /// changes or when the atlas fills. Font handles, IDs, and cached
    /// resolution failures are preserved so the same face/scale remains
    /// stable and does not re-resolve after a reset.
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

    /// Resolves the stable handle for `font` at `scale`. Preserves the
    /// primary-font API: captures the full face identity and delegates
    /// to `fontHandle(for:scale:)`. If CoreText cannot validated-recreate
    /// an exotic primary face, the supplied `font` itself is retained so
    /// a primary frame still gets a non-optional handle.
    func fontHandle(for font: CTFont, scale: CGFloat) -> FontHandle {
        let sanitizedScale = max(1, scale)
        if let last = lastFontHandle, last.scale == sanitizedScale,
            CFEqual(last.font, font)
        {
            return last
        }
        let identity = GlyphFaceIdentity(font: font)
        let key = fontKey(for: identity, scale: sanitizedScale)
        let handle: FontHandle
        if let resolved = fontHandle(for: identity, scale: sanitizedScale) {
            handle = resolved
        } else {
            let fallback = FontHandle(
                id: fontID(for: key), font: font, scale: sanitizedScale)
            fontHandles[key] = fallback
            failedFontKeys.remove(key)
            handle = fallback
        }
        lastFontHandle = handle
        return handle
    }

    /// Resolves/caches the handle for a shaped glyph face identity at
    /// `scale`, recreating the face through
    /// `GlyphFaceIdentity.resolvedFont()`. Returns nil when the identity
    /// cannot be resolved or validated; nil failures are cached per
    /// identity+scale so callers skip the glyph rather than painting it
    /// through the primary face.
    func fontHandle(for identity: GlyphFaceIdentity, scale: CGFloat) -> FontHandle? {
        let sanitizedScale = max(1, scale)
        let key = fontKey(for: identity, scale: sanitizedScale)
        if let cached = fontHandles[key] { return cached }
        if failedFontKeys.contains(key) { return nil }
        fontResolutionAttempts += 1
        guard let font = identity.resolvedFont() else {
            failedFontKeys.insert(key)
            return nil
        }
        let handle = FontHandle(
            id: fontID(for: key), font: font, scale: sanitizedScale)
        fontHandles[key] = handle
        return handle
    }

    private func fontKey(
        for identity: GlyphFaceIdentity, scale: CGFloat
    ) -> FontKey {
        let sanitizedScale = max(1, scale)
        return FontKey(
            identity: identity,
            scaleBits: Float(sanitizedScale).bitPattern)
    }

    /// Registers a stable font ID for an identity/scale key. Font IDs are
    /// never reused within an atlas lifetime, including across reset.
    private func fontID(for key: FontKey) -> Int {
        if let existing = fontIDs[key] { return existing }
        let id = nextFontID
        nextFontID += 1
        fontIDs[key] = id
        return id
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
