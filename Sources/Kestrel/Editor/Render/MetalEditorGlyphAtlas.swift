import CoreGraphics
import CoreText
import Foundation
import KestrelText
import Metal

/// Multi-page glyph atlas for the direct-frame Metal editor renderer
/// (architecture §6.1).
///
/// Entries are keyed by a small `(fontID, glyph)` pair. Font handles are
/// cached by the full `GlyphFaceIdentity` (PostScript name, sanitized
/// point size, symbolic traits, matrix, variation axes/values) plus
/// display scale bits, so primary and fallback faces never share an
/// entry and the PostScript name is resolved once per face/scale handle.
/// Per-glyph fallback identities resolve through
/// `GlyphFaceIdentity.resolvedFont()` and are cached; failed resolutions
/// are cached too so repeated unsupported faces are skipped without
/// re-resolving them for every glyph (and never painted through the
/// primary font).
///
/// Pages:
/// - Two bounded pools of pages back `MTLTexture` 2D arrays: up to
///   `maxPages` `r8Unorm` coverage slices and up to `maxColorPages`
///   `rgba8Unorm` color/emoji slices. Each page has its own shelf packer.
///   Pages are allocated lazily; the color array is only created when a
///   color glyph is first rasterized.
/// - Glyphs are rasterized by CoreText's `CTFontDrawGlyphs` into a
///   reusable scratch context (grayscale coverage for alpha glyphs,
///   RGBA for color/bitmap glyphs). A page is only the destination for
///   the uploaded bitmap; the rasterizer never builds a `CGPath` or a
///   fresh bitmap context per glyph.
///
/// Eviction policy (frame-boundary only):
/// - Rasterization/upload never recycles a page that vertices already
///   emitted in the current frame reference. When a glyph does not fit
///   any existing page and all bounded pages exist, the least-recently
///   used page (ties: lowest index) is only *marked* for eviction and
///   that glyph is skipped for this frame.
/// - Marked pages are actually recycled in `beginFrame()` of a later
///   frame: their cached entries are dropped, their packer is reset and
///   the page becomes writable again at the new frame boundary. No page
///   is ever zeroed, cleared or repacked mid-frame.
/// - `reset()` (font/theme/scale invalidation) drops every cached entry
///   and resets packers; font handles, IDs and cached resolution
///   failures stay stable. Uploaded slices are not zeroed because no
///   cached entry references old texels and every new glyph upload
///   overwrites its full raster rectangle.
///
/// Existing synchronization caveat: pages live in `.shared`
/// `MTLTexture` arrays uploaded through `replace` with no explicit
/// cross-command-buffer GPU fence; the caller/frame cadence is assumed
/// serialized on the main thread, as before.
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
    /// Maximum number of coverage (`r8Unorm`) pages.
    let maxPages: Int
    /// Maximum number of color (`rgba8Unorm`) pages.
    let maxColorPages: Int

    /// Coverage texture array (`maxPages` slices, `r8Unorm`).
    private(set) var coverageTexture: MTLTexture?
    /// Color texture array (`maxColorPages` slices, `rgba8Unorm`),
    /// created lazily on the first color/emoji glyph.
    private(set) var colorTexture: MTLTexture?

    /// Legacy single-texture accessor: the coverage array. Kept for
    /// telemetry/tests that only need to know an atlas texture exists.
    var texture: MTLTexture? { coverageTexture }

    private let device: MTLDevice?
    private let rasterizer = GlyphRasterizer()

    private struct FontKey: Hashable {
        let identity: GlyphFaceIdentity
        let scaleBits: UInt32
    }

    private struct EntryKey: Hashable {
        let fontID: Int
        let glyph: CGGlyph
    }

    private struct Page {
        var packer: GlyphShelfPacker
        var lastUsedFrame = 0
        var pendingEviction = false
        var keys: Set<EntryKey> = []
    }

    private var coveragePages: [Page] = []
    private var colorPages: [Page] = []
    private var cache: [EntryKey: Entry] = [:]

    /// Frame counter incremented on each `beginFrame()`. Pages carry the
    /// last frame that referenced them for LRU page choice.
    private(set) var frameSerial = 0
    /// Number of pages actually recycled at frame boundaries.
    private(set) var evictionCount = 0
    /// Number of explicit `reset()` calls.
    private(set) var resetCount = 0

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

    init(
        device: MTLDevice?, textureSize: Int = 2048, maxPages: Int = 4,
        maxColorPages: Int = 2
    ) {
        let size = max(1, textureSize)
        self.device = device
        self.textureSize = size
        self.maxPages = max(1, maxPages)
        self.maxColorPages = max(1, maxColorPages)
        if let device {
            coverageTexture = Self.makeTextureArray(
                device: device, pixelFormat: .r8Unorm, textureSize: size,
                arrayLength: self.maxPages)
        }
    }

    private static func makeTextureArray(
        device: MTLDevice, pixelFormat: MTLPixelFormat, textureSize: Int,
        arrayLength: Int
    ) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = pixelFormat
        descriptor.width = textureSize
        descriptor.height = textureSize
        descriptor.arrayLength = arrayLength
        descriptor.mipmapLevelCount = 1
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }

    private func ensureColorTexture() -> MTLTexture? {
        if let colorTexture { return colorTexture }
        guard let device else { return nil }
        let texture = Self.makeTextureArray(
            device: device, pixelFormat: .rgba8Unorm, textureSize: textureSize,
            arrayLength: maxColorPages)
        colorTexture = texture
        return texture
    }

    /// Number of cached glyph entries (including cached empty glyphs).
    var cachedGlyphCount: Int { cache.count }

    /// Number of coverage pages allocated so far.
    var coveragePageCount: Int { coveragePages.count }
    /// Number of color pages allocated so far.
    var colorPageCount: Int { colorPages.count }
    /// True when at least one page (coverage or color) is awaiting
    /// frame-boundary recycling.
    var hasPendingEviction: Bool {
        coveragePages.contains { $0.pendingEviction }
            || colorPages.contains { $0.pendingEviction }
    }

    /// Marks the start of one rendered frame. This is the ONLY point
    /// where marked pages are recycled: cached entries belonging to them
    /// are dropped and their packers reset. Vertices emitted in the
    /// previous frame are already encoded; the new frame has not emitted
    /// any vertices yet, so no page referenced by a just-encoded vertex
    /// is repacked mid-frame.
    func beginFrame() {
        frameSerial &+= 1
        evictPendingPages(in: &coveragePages)
        evictPendingPages(in: &colorPages)
    }

    /// Marks the end of a rendered frame. Eviction remains deferred to
    /// the next `beginFrame()`.
    func endFrame() {}

    private func evictPendingPages(in pages: inout [Page]) {
        for index in pages.indices where pages[index].pendingEviction {
            for key in pages[index].keys {
                cache.removeValue(forKey: key)
            }
            pages[index].keys.removeAll(keepingCapacity: true)
            pages[index].packer.reset()
            pages[index].pendingEviction = false
            pages[index].lastUsedFrame = 0
            evictionCount += 1
        }
    }

    /// Drops every cached glyph and resets packers. Used on font
    /// changes. Font handles, IDs, and cached resolution failures are
    /// preserved so the same face/scale remains stable and does not
    /// re-resolve after a reset.
    func reset() {
        resetCount += 1
        cache.removeAll(keepingCapacity: true)
        for index in coveragePages.indices {
            coveragePages[index].packer.reset()
            coveragePages[index].keys.removeAll(keepingCapacity: true)
            coveragePages[index].pendingEviction = false
            coveragePages[index].lastUsedFrame = 0
        }
        for index in colorPages.indices {
            colorPages[index].packer.reset()
            colorPages[index].keys.removeAll(keepingCapacity: true)
            colorPages[index].pendingEviction = false
            colorPages[index].lastUsedFrame = 0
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
    /// Returns nil when the glyph could not be placed because all bounded
    /// pages are full and a page was marked for eviction at the next
    /// frame boundary (the glyph is skipped rather than recycling a page
    /// mid-frame). Path-less glyphs return a cached zero-size entry so
    /// callers skip them without re-rasterizing.
    func entry(glyph: CGGlyph, font: FontHandle) -> Entry? {
        let key = EntryKey(fontID: font.id, glyph: glyph)
        if let cached = cache[key] {
            markPageUsed(for: cached)
            return cached
        }

        let isColor = GlyphRasterizer.hasColorGlyphs(font: font.font)
        let raster: GlyphRaster?
        if isColor {
            raster = rasterizer.rasterizeColorGlyph(
                glyph: glyph, font: font.font, scale: font.scale)
        } else {
            raster = rasterizer.rasterizeAlpha(
                glyph: glyph, font: font.font, scale: font.scale)
        }
        guard let raster else {
            let empty = Self.emptyEntry()
            cache[key] = empty
            return empty
        }
        guard raster.width <= textureSize, raster.height <= textureSize else {
            // A glyph larger than a page cannot ever be placed; keep the
            // old atlas behavior of caching a transparent entry.
            let empty = Self.emptyEntry()
            cache[key] = empty
            return empty
        }

        if isColor {
            return insertEntry(
                raster, key: key, isColor: true, pages: &colorPages,
                maxPageCount: maxColorPages)
        }
        return insertEntry(
            raster, key: key, isColor: false, pages: &coveragePages,
            maxPageCount: maxPages)
    }

    private static func emptyEntry() -> Entry {
        Entry(
            x: 0, y: 0, width: 1, height: 1,
            offsetX: 0, topAboveBaseline: 0,
            widthPoints: 0, heightPoints: 0)
    }

    private func markPageUsed(for entry: Entry) {
        guard !entry.isEmpty else { return }
        if entry.isColor {
            if entry.pageIndex < colorPages.count {
                colorPages[entry.pageIndex].lastUsedFrame = frameSerial
            }
        } else if entry.pageIndex < coveragePages.count {
            coveragePages[entry.pageIndex].lastUsedFrame = frameSerial
        }
    }

    private func insertEntry(
        _ raster: GlyphRaster, key: EntryKey, isColor: Bool,
        pages: inout [Page], maxPageCount: Int
    ) -> Entry? {
        for index in pages.indices where !pages[index].pendingEviction {
            if let origin = pages[index].packer.insert(
                width: raster.width, height: raster.height)
            {
                pages[index].lastUsedFrame = frameSerial
                pages[index].keys.insert(key)
                return upload(
                    raster, at: origin, pageIndex: index, isColor: isColor,
                    key: key)
            }
        }
        if pages.count < maxPageCount {
            var packer = GlyphShelfPacker(width: textureSize, height: textureSize)
            guard
                let origin = packer.insert(
                    width: raster.width, height: raster.height)
            else { return nil }
            var page = Page(packer: packer)
            page.lastUsedFrame = frameSerial
            page.keys.insert(key)
            pages.append(page)
            let index = pages.count - 1
            return upload(
                raster, at: origin, pageIndex: index, isColor: isColor, key: key)
        }
        // Bounded page set is full: mark the least-recently used page for
        // recycling at the next frame boundary only. The current frame's
        // already-emitted vertices keep referencing valid texels and this
        // overflow glyph is skipped until a later frame.
        if let victim = pages.indices
            .filter({ !pages[$0].pendingEviction })
            .min(by: { pages[$0].lastUsedFrame < pages[$1].lastUsedFrame })
        {
            pages[victim].pendingEviction = true
        }
        return nil
    }

    private func upload(
        _ raster: GlyphRaster, at origin: (x: Int, y: Int), pageIndex: Int,
        isColor: Bool, key: EntryKey
    ) -> Entry? {
        let texture: MTLTexture?
        if isColor {
            texture = ensureColorTexture()
        } else {
            texture = coverageTexture
        }
        if let texture {
            if let rgba = raster.rgba {
                let bytesPerRow = raster.width * 4
                rgba.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        texture.replace(
                            region: MTLRegionMake2D(
                                origin.x, origin.y, raster.width, raster.height),
                            mipmapLevel: 0, slice: pageIndex, withBytes: base,
                            bytesPerRow: bytesPerRow,
                            bytesPerImage: bytesPerRow * raster.height)
                    }
                }
            } else {
                let bytesPerRow = raster.width
                raster.alpha.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        texture.replace(
                            region: MTLRegionMake2D(
                                origin.x, origin.y, raster.width, raster.height),
                            mipmapLevel: 0, slice: pageIndex, withBytes: base,
                            bytesPerRow: bytesPerRow,
                            bytesPerImage: bytesPerRow * raster.height)
                    }
                }
            }
        }
        let entry = Entry(
            x: origin.x, y: origin.y, width: raster.width, height: raster.height,
            offsetX: raster.bounds.minX,
            topAboveBaseline: raster.bounds.maxY,
            widthPoints: raster.bounds.width,
            heightPoints: raster.bounds.height,
            pageIndex: pageIndex,
            isColor: isColor)
        cache[key] = entry
        return entry
    }
}
