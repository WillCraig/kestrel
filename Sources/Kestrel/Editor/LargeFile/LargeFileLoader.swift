import Foundation
import os

/// Bounded file reading for large files (issue #13).
///
/// The preview path reads at most `maxBytes` from the front of the
/// file — never proportional to file size — so a 500 MB file costs
/// the same bounded memory as a 40 MB one. Decoding mirrors
/// kestrel-core's load philosophy (invalid bytes become U+FFFD via a
/// lossy decode, never a crash); the full-text editable path in the
/// model stays strict UTF-8 as before, so small binary files are
/// still rejected there.
public enum LargeFileLoader {
    /// A bounded head-of-file preview plus the facts the UI needs to
    /// describe it honestly.
    public struct Preview: Equatable {
        /// Decoded preview text, cut at a line boundary when truncated.
        public let text: String
        /// Bytes actually read from disk (at most the requested limit).
        public let bytesRead: Int
        /// Total size of the file on disk.
        public let totalBytes: UInt64

        public init(text: String, bytesRead: Int, totalBytes: UInt64) {
            self.text = text
            self.bytesRead = bytesRead
            self.totalBytes = totalBytes
        }

        /// Whether the file continues beyond what was read.
        public var isTruncated: Bool { UInt64(bytesRead) < totalBytes }
    }

    private static let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "LargeFile")

    /// Size of the file at `url` in bytes, or nil if it cannot be
    /// stat'ed. Uses `resourceValues`, which does not read file data.
    public static func fileSize(at url: URL) -> UInt64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return UInt64(size)
    }

    /// Reads at most `maxBytes` bytes from the start of `url` and
    /// decodes them as UTF-8 (lossy: invalid sequences, including a
    /// multi-byte character cut by the limit, become U+FFFD and are
    /// then trimmed away with the partial last line). Returns nil
    /// only when the file cannot be opened or read.
    public static func preview(at url: URL, maxBytes: Int) -> Preview? {
        let totalBytes = fileSize(at: url) ?? 0
        let data: Data? = signposter.withIntervalSignpost("PreviewRead") {
            guard let handle = try? FileHandle(forReadingFrom: url) else {
                return nil
            }
            defer { try? handle.close() }
            do {
                return try handle.read(upToCount: max(maxBytes, 0))
            } catch {
                return nil
            }
        }
        guard let data else { return nil }
        let isTruncated = UInt64(data.count) < totalBytes
        let text = trimmedPreviewText(
            decoding: data, isTruncated: isTruncated)
        return Preview(
            text: text, bytesRead: data.count, totalBytes: totalBytes)
    }

    /// Decodes `data` as UTF-8 and, when the data is a truncated head
    /// of a larger file, drops the partial last line so the preview
    /// never ends mid-line (or mid-character, which the lossy decode
    /// surfaces as a trailing U+FFFD).
    public static func trimmedPreviewText(
        decoding data: Data, isTruncated: Bool
    ) -> String {
        decodedText(from: data, isTruncated: isTruncated)
    }

    /// Trims already-decoded preview text to `maxBytes` of UTF-8 and
    /// then to a line boundary. Used when memory pressure demotes a
    /// loaded document to a preview: the head is kept, the tail (the
    /// memory) is released.
    public static func trimmedPreviewText(
        _ text: String, maxBytes: Int, isTruncated: Bool
    ) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let head = Data(text.utf8.prefix(max(maxBytes, 0)))
        return decodedText(from: head, isTruncated: isTruncated)
    }

    private static func decodedText(from data: Data, isTruncated: Bool) -> String {
        // Strict first: a clean UTF-8 head decodes exactly. Lossy
        // fallback mirrors the core loader for invalid input.
        let text = String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
        guard isTruncated,
              let lastNewline = text.lastIndex(of: "\n"),
              lastNewline > text.startIndex
        else { return text }
        return String(text[...lastNewline])
    }
}
