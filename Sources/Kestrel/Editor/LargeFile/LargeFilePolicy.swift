import Foundation

/// Which regions of a large file get syntax highlighting. Swift mirror
/// of kestrel-buffer's `HighlightScope` (kestrel-core
/// `crates/buffer/src/load.rs`).
public enum HighlightScope: Equatable, CaseIterable {
    case full
    case viewportOnly
}

/// Feature degradation policy for a buffer of a given size. Swift mirror
/// of kestrel-buffer's `FeaturePolicy`: large files trade expensive
/// features for a responsive first paint and bounded memory.
public struct FeaturePolicy: Equatable {
    /// Whether long lines are soft-wrapped.
    public var softWrap: Bool
    /// How much of the buffer is syntax-highlighted.
    public var highlightScope: HighlightScope
    /// Whether a language server is attached by default.
    public var lspEnabledByDefault: Bool

    public init(
        softWrap: Bool,
        highlightScope: HighlightScope,
        lspEnabledByDefault: Bool
    ) {
        self.softWrap = softWrap
        self.highlightScope = highlightScope
        self.lspEnabledByDefault = lspEnabledByDefault
    }

    /// Everything on.
    public static let full = FeaturePolicy(
        softWrap: true, highlightScope: .full, lspEnabledByDefault: true)

    /// The degraded policy kestrel-core applies at/above its threshold:
    /// no soft wrap, viewport-only highlighting, no LSP by default.
    public static let largeFile = FeaturePolicy(
        softWrap: false, highlightScope: .viewportOnly, lspEnabledByDefault: false)
}

/// Large-file mode: files at or over `thresholdBytes` get the degraded
/// `FeaturePolicy`. Swift mirror of kestrel-buffer's `LargeFileMode`.
///
/// The C ABI (`kestrel.h`) does not expose buffer loading or
/// `LargeFileMode` yet, so the Swift shell mirrors the core constants
/// (default threshold 8 MiB, `DEFAULT_LARGE_FILE_THRESHOLD_BYTES`) as
/// platform glue. Bump the pinned core and this mirror together; when
/// the C ABI grows a load call, replace this type with its result.
///
/// Memory pressure feeds the threshold: `effectiveThresholdBytes`
/// halves it under low memory and quarters it under critical memory, so
/// borderline files degrade *before* available memory runs out.
public struct LargeFileMode: Equatable {
    /// Size in bytes at or above which a file counts as large.
    public var thresholdBytes: UInt64

    public init(thresholdBytes: UInt64 = LargeFileMode.defaultThresholdBytes) {
        self.thresholdBytes = max(thresholdBytes, 1)
    }

    /// kestrel-core's `DEFAULT_LARGE_FILE_THRESHOLD_BYTES` (8 MiB).
    public static let defaultThresholdBytes: UInt64 = 8 * 1024 * 1024

    public static let `default` = LargeFileMode()

    /// Whether a file of `byteLen` bytes opens in large-file mode at
    /// this mode's (unadjusted) threshold. Mirrors the core exactly.
    public func isLarge(fileBytes byteLen: UInt64) -> Bool {
        byteLen >= thresholdBytes
    }

    /// Feature policy for a file of `byteLen` bytes at the unadjusted
    /// threshold. Mirrors the core exactly.
    public func policy(fileBytes byteLen: UInt64) -> FeaturePolicy {
        isLarge(fileBytes: byteLen) ? .largeFile : .full
    }

    /// Threshold after memory adjustment: full at `.normal`, half at
    /// `.elevated`, quarter at `.critical` (8 MiB -> 4 MiB -> 2 MiB).
    public func effectiveThresholdBytes(for level: MemoryPressureLevel) -> UInt64 {
        switch level {
        case .normal:
            return thresholdBytes
        case .elevated:
            return max(thresholdBytes / 2, 1)
        case .critical:
            return max(thresholdBytes / 4, 1)
        }
    }
}

/// Shell-side limits that keep opening huge files bounded. These are
/// Swift-shell concerns (the shell holds a `String` and hands it to
/// `TextEditor`, which copies it again), not core policy: kestrel-core
/// loads large files chunk-wise into a rope, but until the C ABI
/// exposes that load the shell must never materialize a huge file.
public struct LargeFileLimits: Equatable {
    /// Files at or over this size are never read fully into memory;
    /// only a bounded preview is read (see `LargeFileLoader`). 32 MiB
    /// keeps a `String` plus `TextEditor` copies comfortably inside
    /// any iPad's per-app budget while covering every realistic
    /// Advent of Code input by a wide margin.
    public var fullTextLimitBytes: UInt64
    /// Bytes read for a preview-only document. One chunk, never more,
    /// regardless of file size (100 MB and 500 MB cost the same).
    public var previewByteLimit: Int

    public init(
        fullTextLimitBytes: UInt64 = 32 * 1024 * 1024,
        previewByteLimit: Int = 512 * 1024
    ) {
        self.fullTextLimitBytes = max(fullTextLimitBytes, 1)
        self.previewByteLimit = max(previewByteLimit, 1)
    }

    public static let `default` = LargeFileLimits()
}

/// How far a document is degraded relative to a normal editable file.
/// Ordered so `max` picks the worse of the size-based and
/// memory-based tiers.
public enum LargeFileDegradation: Int, Comparable, CaseIterable {
    /// Full fidelity: editable `TextEditor`, all features per policy.
    case none = 0
    /// Core large-file policy applies (paused features in the
    /// assessment's `FeaturePolicy`), but the full text is loaded and
    /// editable.
    case largeFile = 1
    /// The shell holds only a bounded preview of the file, never the
    /// whole text. Rendering and editing switch to read-only preview;
    /// saving is refused so a preview can never overwrite the file.
    case previewOnly = 2

    public static func < (lhs: LargeFileDegradation, rhs: LargeFileDegradation) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Short user-facing label (inspector, diagnostics).
    public var displayName: String {
        switch self {
        case .none: return "Full"
        case .largeFile: return "Large file"
        case .previewOnly: return "Preview only"
        }
    }
}

/// Result of classifying one file against its size and the current
/// memory headroom. Pure value type: every banner string and every
/// feature gate in the shell derives from here, so the thresholds are
/// unit-testable without opening a file or touching UIKit.
public struct LargeFileAssessment: Equatable {
    /// Size of the file on disk, in bytes.
    public let fileBytes: UInt64
    /// Available memory sampled when the assessment was made.
    public let availableBytes: UInt64
    /// Memory level at assessment time.
    public let memoryLevel: MemoryPressureLevel
    /// Large-file threshold after memory adjustment.
    public let effectiveThresholdBytes: UInt64
    /// How degraded this document is (worse of size tier and memory tier).
    public let degradation: LargeFileDegradation
    /// Feature policy implied by the *effective* classification: the
    /// core degraded policy whenever the file counts as large, full
    /// policy below the effective threshold.
    public let featurePolicy: FeaturePolicy
    /// True when memory pressure — not file size alone — pushed this
    /// document into a worse tier than its size would produce.
    public let escalatedByMemory: Bool
    /// Preview budget applied if this document is preview-only.
    public let previewByteLimit: Int

    public init(
        fileBytes: UInt64,
        availableBytes: UInt64,
        memoryLevel: MemoryPressureLevel,
        effectiveThresholdBytes: UInt64,
        degradation: LargeFileDegradation,
        featurePolicy: FeaturePolicy,
        escalatedByMemory: Bool,
        previewByteLimit: Int
    ) {
        self.fileBytes = fileBytes
        self.availableBytes = availableBytes
        self.memoryLevel = memoryLevel
        self.effectiveThresholdBytes = effectiveThresholdBytes
        self.degradation = degradation
        self.featurePolicy = featurePolicy
        self.escalatedByMemory = escalatedByMemory
        self.previewByteLimit = previewByteLimit
    }

    /// Whether the file counts as large at the effective threshold.
    public var isLarge: Bool { fileBytes >= effectiveThresholdBytes }

    /// Whether the full text may be loaded and edited in a text editor.
    /// Note a document can be `previewOnly` yet still hold its full
    /// text (memory dropped after it was loaded cleanly); the model
    /// tracks that separately via `EditorDocument.holdsFullText`.
    public var allowsFullTextEditing: Bool { degradation != .previewOnly }

    /// Copy with a forced degradation tier, adjusting the feature
    /// policy to match (degraded whenever the tier is not `.none`).
    /// `escalatedByMemory` is preserved: it describes the fresh
    /// assessment, so a preview forced sticky after memory recovered
    /// does not claim memory is still low. Used to keep a preview
    /// sticky: once a document's full text has been released,
    /// recovering memory must not "un-preview" it into an editable
    /// text editor holding only the excerpt.
    public func withDegradation(_ newDegradation: LargeFileDegradation) -> LargeFileAssessment {
        LargeFileAssessment(
            fileBytes: fileBytes,
            availableBytes: availableBytes,
            memoryLevel: memoryLevel,
            effectiveThresholdBytes: effectiveThresholdBytes,
            degradation: newDegradation,
            featurePolicy: newDegradation == .none ? .full : .largeFile,
            escalatedByMemory: escalatedByMemory,
            previewByteLimit: previewByteLimit)
    }

    /// Human-readable names of the features paused for this file, in
    /// banner order. Empty when `degradation == .none`.
    public var pausedFeatures: [String] {
        guard degradation != .none else { return [] }
        var features: [String] = []
        if !featurePolicy.softWrap {
            features.append("Soft wrap")
        }
        if featurePolicy.highlightScope == .viewportOnly {
            features.append("Full syntax highlighting")
        }
        if !featurePolicy.lspEnabledByDefault {
            features.append("Language server")
        }
        if degradation == .previewOnly {
            features.append("Editing")
        }
        return features
    }

    /// Banner headline. Empty when there is nothing to explain.
    public var bannerTitle: String {
        switch degradation {
        case .none:
            return ""
        case .largeFile:
            return "Large file — some features are paused"
        case .previewOnly:
            return "Large file preview — editing is paused"
        }
    }

    /// Banner body: sizes, what is happening, and (when memory caused
    /// it) the current free memory. Empty when `degradation == .none`.
    public var bannerDetail: String {
        let size = LargeFileAssessment.formattedBytes(fileBytes)
        var detail: String
        switch degradation {
        case .none:
            return ""
        case .largeFile:
            detail = "\(size) file. Kestrel paused heavy features to keep "
                + "scrolling and typing responsive; the file stays editable."
        case .previewOnly:
            detail = "Showing the first "
                + "\(LargeFileAssessment.formattedBytes(UInt64(previewByteLimit))) "
                + "of \(size). The rest stays on disk, so opening this file "
                + "cannot run out of memory."
        }
        if escalatedByMemory {
            detail += " Memory is low right now ("
                + "\(LargeFileAssessment.formattedBytes(availableBytes)) free)."
        }
        return detail
    }

    /// One combined string for VoiceOver: title, detail and the paused
    /// feature list, so the banner reads as a single announcement.
    public var accessibilityLabel: String {
        guard degradation != .none else { return "" }
        var label = bannerTitle
        if !bannerDetail.isEmpty {
            label += ". \(bannerDetail)"
        }
        if !pausedFeatures.isEmpty {
            label += " Paused: \(pausedFeatures.joined(separator: ", "))."
        }
        return label
    }

    /// File-style byte counts ("100 MB", "512 KB") for banner text.
    public static func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(
            fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

/// Classifies a file by combining kestrel-core's size policy with the
/// memory watchdog's current level. Deterministic and allocation-free:
/// the same inputs always produce the same assessment.
public enum LargeFileAssessor {
    public static func assess(
        fileBytes: UInt64,
        availableBytes: UInt64,
        thresholds: MemoryPressureThresholds = .default,
        mode: LargeFileMode = .default,
        limits: LargeFileLimits = .default
    ) -> LargeFileAssessment {
        let level = MemoryPressureLevel.level(
            availableBytes: availableBytes, thresholds: thresholds)
        let effectiveThreshold = mode.effectiveThresholdBytes(for: level)
        let isLarge = fileBytes >= effectiveThreshold

        // Tier from size alone (core policy + shell full-text limit).
        let sizeTier: LargeFileDegradation
        if fileBytes >= limits.fullTextLimitBytes {
            sizeTier = .previewOnly
        } else if mode.isLarge(fileBytes: fileBytes) {
            sizeTier = .largeFile
        } else {
            sizeTier = .none
        }

        // Tier from memory: at critical pressure every effectively-large
        // file becomes preview-only, whatever its size tier was.
        let memoryTier: LargeFileDegradation
        if isLarge && level == .critical {
            memoryTier = .previewOnly
        } else if isLarge {
            memoryTier = .largeFile
        } else {
            memoryTier = .none
        }

        let degradation = max(sizeTier, memoryTier)
        return LargeFileAssessment(
            fileBytes: fileBytes,
            availableBytes: availableBytes,
            memoryLevel: level,
            effectiveThresholdBytes: effectiveThreshold,
            degradation: degradation,
            featurePolicy: isLarge ? .largeFile : .full,
            escalatedByMemory: degradation > sizeTier,
            previewByteLimit: limits.previewByteLimit
        )
    }
}
