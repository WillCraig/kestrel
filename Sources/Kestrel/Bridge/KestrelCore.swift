import Foundation

/// Placeholder bridge to kestrel-core.
///
/// Today this is pure Swift so the app builds without the Rust library. The
/// backlog replaces it with calls into the kestrel-capi C ABI
/// (include/kestrel.h) linked from KestrelCore.xcframework.
final class KestrelCore {
    /// Version reported by the core. Placeholder until the xcframework is linked.
    var version: String { "0.1.0-placeholder" }
}
