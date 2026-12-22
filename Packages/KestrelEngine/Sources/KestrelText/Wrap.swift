// Ported from core/crates/text/src/wrap.rs
// Soft wrapping: turn logical lines into display rows.
import Foundation

@inline(__always)
func sanitizeWidth(_ w: Double) -> Double {
    if w.isFinite && w > 0.0 { return w }
    return 0.0
}

@inline(__always)
func sanitizeAtX(_ x: Double) -> Double {
    if x.isFinite && x > 0.0 { return x }
    return 0.0
}

/// Distance from `atX` to the next multiple of `stop` (a full `stop` when already on a stop).
func toNextStop(_ atX: Double, _ stop: Double) -> Double {
    let rem = sanitizeAtX(atX).truncatingRemainder(dividingBy: stop)
    if rem == 0.0 { return stop }
    return stop - rem
}

/// Supplies the advance width of characters in wrap units.
public protocol WidthProvider {
    /// Advance width of `ch` when the pen is at `atX` in wrap units.
    func advance(_ ch: Unicode.Scalar, atX: Double) -> Double

    /// Advance width of one extended grapheme cluster `cluster` when the pen is at `atX`.
    func clusterWidth(of cluster: String, atX: Double) -> Double

    /// Total advance of `s` starting with the pen at `atX`, measured per grapheme cluster.
    func width(of s: String, atX: Double) -> Double

    /// Advance width of a single space.
    func spaceWidth() -> Double
}

extension WidthProvider {
    public func clusterWidth(of cluster: String, atX: Double) -> Double {
        var x = atX
        var total = 0.0
        for ch in cluster.unicodeScalars {
            let w = sanitizeWidth(advance(ch, atX: x))
            x += w
            total += w
        }
        return total
    }

    public func width(of s: String, atX: Double) -> Double {
        var x = atX
        var total = 0.0
        for cluster in splitGraphemes(s) {
            let w = sanitizeWidth(clusterWidth(of: cluster.text, atX: x))
            x += w
            total += w
        }
        return total
    }

    public func spaceWidth() -> Double {
        sanitizeWidth(advance(" ", atX: 0.0))
    }
}

/// Column-based widths: a non-tab grapheme advances by its display-column width.
public struct ColumnWidth: WidthProvider, Equatable {
    /// Tab stop interval in columns, at least 1.
    public var tabWidth: Int

    /// Creates a column width provider; `tabWidth` of 0 is clamped to 1.
    public init(_ tabWidth: Int) {
        self.tabWidth = max(tabWidth, 1)
    }

    public init(tabWidth: Int) {
        self.init(tabWidth)
    }

    public static func new(_ tabWidth: Int) -> ColumnWidth {
        ColumnWidth(tabWidth)
    }

    public func advance(_ ch: Unicode.Scalar, atX: Double) -> Double {
        if ch.value == 0x09 {
            return toNextStop(atX, Double(max(tabWidth, 1)))
        }
        return Double(charGraphemeWidth(ch))
    }

    public func clusterWidth(of cluster: String, atX: Double) -> Double {
        if cluster == "\t" {
            return toNextStop(atX, Double(max(tabWidth, 1)))
        }
        return Double(graphemeWidth(cluster))
    }
}

/// Fixed-pitch pixel/point widths.
public struct MonospaceWidth: WidthProvider, Equatable {
    /// Advance of one display column of a non-tab character.
    public var charWidth: Double
    /// Tab stop interval; non-positive or non-finite falls back to `charWidth`.
    public var tabWidth: Double

    public init(charWidth: Double, tabWidth: Double) {
        self.charWidth = charWidth
        self.tabWidth = tabWidth
    }

    public init(_ charWidth: Double, _ tabWidth: Double) {
        self.init(charWidth: charWidth, tabWidth: tabWidth)
    }

    public static func new(_ charWidth: Double, _ tabWidth: Double) -> MonospaceWidth {
        MonospaceWidth(charWidth, tabWidth)
    }

    public func advance(_ ch: Unicode.Scalar, atX: Double) -> Double {
        if ch.value == 0x09 {
            if tabWidth.isFinite && tabWidth > 0.0 {
                return toNextStop(atX, tabWidth)
            }
            return sanitizeWidth(charWidth)
        }
        return sanitizeWidth(charWidth) * Double(charGraphemeWidth(ch))
    }

    public func clusterWidth(of cluster: String, atX: Double) -> Double {
        if cluster == "\t" {
            if tabWidth.isFinite && tabWidth > 0.0 {
                return toNextStop(atX, tabWidth)
            }
            return sanitizeWidth(charWidth)
        }
        return sanitizeWidth(charWidth) * Double(graphemeWidth(cluster))
    }
}

/// Adapter for a closure measuring non-tab characters.
public struct CharWidth: WidthProvider {
    private let measure: (Unicode.Scalar) -> Double
    private let tabWidth: Double

    public init(_ measure: @escaping (Unicode.Scalar) -> Double, tabWidth: Double) {
        self.measure = measure
        self.tabWidth = tabWidth
    }

    public init(measure: @escaping (Unicode.Scalar) -> Double, tabWidth: Double) {
        self.init(measure, tabWidth: tabWidth)
    }

    public static func new(
        _ measure: @escaping (Unicode.Scalar) -> Double,
        tabWidth: Double
    ) -> CharWidth {
        CharWidth(measure, tabWidth: tabWidth)
    }

    public func advance(_ ch: Unicode.Scalar, atX: Double) -> Double {
        if ch.value == 0x09 && tabWidth.isFinite && tabWidth > 0.0 {
            return toNextStop(atX, tabWidth)
        }
        return sanitizeWidth(measure(ch))
    }
}

/// Configuration for wrapping: a maximum row width and how to measure.
public struct WrapConfig {
    /// Maximum display-row width in provider units. Non-positive, NaN and infinite mean no wrapping.
    public var width: Double
    /// Provider used to measure characters.
    public var provider: any WidthProvider
    /// Whether continuation rows carry the logical line's leading indent. Defaults to true.
    public var preserveIndent: Bool

    public init(width: Double, provider: any WidthProvider) {
        self.width = width
        self.provider = provider
        self.preserveIndent = true
    }

    public init(width: Double, provider: any WidthProvider, preserveIndent: Bool) {
        self.width = width
        self.provider = provider
        self.preserveIndent = preserveIndent
    }

    public static func new(width: Double, provider: any WidthProvider) -> WrapConfig {
        WrapConfig(width: width, provider: provider)
    }

    public func withPreserveIndent(_ preserve: Bool) -> WrapConfig {
        var copy = self
        copy.preserveIndent = preserve
        return copy
    }

    /// The width actually enforced: `width` itself when finite and positive, otherwise unbounded.
    public func effectiveWidth() -> Double {
        if width.isFinite && width > 0.0 { return width }
        return .infinity
    }
}

/// One display row of a logical line and its segment of the line.
public struct Segment: Equatable {
    /// Byte range within the logical line (terminator excluded).
    public var byteRange: Range<Int>
    /// Virtual leading width of this row: 0 for first row, preserved indent for continuations.
    public var indentWidth: Double
    /// Rendered width of this row including `indentWidth`, excluding trailing separator bytes.
    public var width: Double

    public init(byteRange: Range<Int>, indentWidth: Double, width: Double) {
        self.byteRange = byteRange
        self.indentWidth = indentWidth
        self.width = width
    }

    /// Length of this segment's byte range in the logical line.
    public var byteLen: Int { byteRange.upperBound - byteRange.lowerBound }
}

struct LineEntry: Equatable {
    var firstRow: Int
    var rows: Int
    var byteLen: Int
}

/// Incremental map between logical (buffer) lines and display rows.
public struct WrapMap {
    public private(set) var config: WrapConfig
    private var lines: [LineEntry]
    private var segments: [Segment]

    /// Builds a map by wrapping every line in `lines`. A trailing terminator is stripped.
    public init(config: WrapConfig, lines: [String]) {
        self.config = config
        self.lines = []
        self.segments = []
        rebuild(lines)
    }

    public static func new(config: WrapConfig, lines: [String]) -> WrapMap {
        WrapMap(config: config, lines: lines)
    }

    /// Re-wraps all lines with the existing config, discarding the old map.
    public mutating func rebuild(_ newLines: [String]) {
        var entries: [LineEntry] = []
        var segs: [Segment] = []
        entries.reserveCapacity(newLines.count)
        segs.reserveCapacity(newLines.count)
        for line in newLines {
            let byteLen = stripLineEnding(line).utf8.count
            let firstRow = segs.count
            wrapLineInto(line, config, &segs)
            entries.append(
                LineEntry(firstRow: firstRow, rows: segs.count - firstRow, byteLen: byteLen)
            )
        }
        self.lines = entries
        self.segments = segs
    }

    /// Changes the wrap width and re-wraps all supplied `lines`.
    public mutating func resize(_ width: Double, lines newLines: [String]) {
        config.width = width
        rebuild(newLines)
    }

    /// Replaces the whole config and re-wraps all supplied `lines`.
    public mutating func rebuildWith(_ newConfig: WrapConfig, lines newLines: [String]) {
        config = newConfig
        rebuild(newLines)
    }

    static func applyEditBoundsViolation(firstLine: Int, removedLines: Int, lineCount: Int)
        -> String?
    {
        if firstLine > lineCount {
            return "applyEdit: first_line \(firstLine) out of bounds for \(lineCount) lines"
        }
        if removedLines > lineCount - firstLine {
            return
                "applyEdit: removing \(removedLines) lines at \(firstLine) out of bounds for \(lineCount) lines"
        }
        return nil
    }

    /// Splices an edit into the map, replacing removed lines with freshly wrapped lines.
    public mutating func applyEdit(firstLine: Int, removedLines: Int, newLines: [String]) {
        if let violation = WrapMap.applyEditBoundsViolation(
            firstLine: firstLine, removedLines: removedLines, lineCount: lines.count
        ) {
            preconditionFailure(violation)
        }

        let baseRow: Int
        if firstLine < lines.count {
            baseRow = lines[firstLine].firstRow
        } else {
            baseRow = segments.count
        }
        var removedRows = 0
        for idx in firstLine..<(firstLine + removedLines) {
            removedRows += lines[idx].rows
        }

        var tempSegments: [Segment] = []
        var tempLines: [LineEntry] = []
        for line in newLines {
            let byteLen = stripLineEnding(line).utf8.count
            let start = tempSegments.count
            wrapLineInto(line, config, &tempSegments)
            tempLines.append(
                LineEntry(
                    firstRow: baseRow + start,
                    rows: tempSegments.count - start,
                    byteLen: byteLen
                )
            )
        }
        let insertedLines = tempLines.count
        let insertedRows = tempSegments.count
        let delta = insertedRows - removedRows

        segments.replaceSubrange(baseRow..<(baseRow + removedRows), with: tempSegments)
        lines.replaceSubrange(firstLine..<(firstLine + removedLines), with: tempLines)

        if delta != 0 {
            for idx in (firstLine + insertedLines)..<lines.count {
                lines[idx].firstRow += delta
            }
        }
    }

    /// Number of logical lines in the map.
    public var lineCount: Int { lines.count }

    /// Number of display rows in the map.
    public var rowCount: Int { segments.count }

    /// Display-row range for a logical line, or nil if `line` is out of bounds.
    public func rowRangeForLine(_ line: Int) -> Range<Int>? {
        guard line >= 0 && line < lines.count else { return nil }
        let entry = lines[line]
        return entry.firstRow..<(entry.firstRow + entry.rows)
    }

    /// Number of display rows a logical line wraps into, or nil if out of bounds.
    public func rowCountForLine(_ line: Int) -> Int? {
        guard line >= 0 && line < lines.count else { return nil }
        return lines[line].rows
    }

    /// Byte length of a logical line excluding its terminator.
    public func lineByteLen(_ line: Int) -> Int? {
        guard line >= 0 && line < lines.count else { return nil }
        return lines[line].byteLen
    }

    /// Segments of a logical line, in display order.
    public func segmentsForLine(_ line: Int) -> ArraySlice<Segment>? {
        guard line >= 0 && line < lines.count else { return nil }
        let entry = lines[line]
        return segments[entry.firstRow..<(entry.firstRow + entry.rows)]
    }

    /// Segment for a display row, or nil if `row` is out of bounds.
    public func segment(_ row: Int) -> Segment? {
        guard row >= 0 && row < segments.count else { return nil }
        return segments[row]
    }

    /// Logical line containing a display row, via binary search over line offsets.
    public func lineForRow(_ row: Int) -> Int? {
        if row < 0 || row >= segments.count { return nil }
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if lines[mid].firstRow <= row {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo == 0 ? nil : lo - 1
    }

    /// Maps a byte offset within a logical line to `(displayRow, byteOffsetWithinSegment)`.
    public func locate(line: Int, byteOffset: Int) -> (row: Int, within: Int)? {
        guard line >= 0 && line < lines.count else { return nil }
        let entry = lines[line]
        if byteOffset > entry.byteLen { return nil }
        var lo = 0
        var hi = entry.rows
        while lo < hi {
            let mid = (lo + hi) >> 1
            let seg = segments[entry.firstRow + mid]
            if seg.byteRange.lowerBound <= byteOffset {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo > 0 else { return nil }
        let idx = lo - 1
        let seg = segments[entry.firstRow + idx]
        return (entry.firstRow + idx, byteOffset - seg.byteRange.lowerBound)
    }

    /// Internal lookup used by tests in place of indexing private storage.
    func _segment(_ row: Int) -> Segment? { segment(row) }
}

/// Wraps a single logical line with `config`, returning its segments.
public func wrapLine(_ line: String, _ config: WrapConfig) -> [Segment] {
    var out: [Segment] = []
    wrapLineInto(line, config, &out)
    return out
}

func stripLineEnding(_ line: String) -> String {
    let scalars = line.unicodeScalars
    if scalars.count >= 2 {
        let last = scalars[scalars.index(scalars.endIndex, offsetBy: -1)]
        let secondLast = scalars[scalars.index(scalars.endIndex, offsetBy: -2)]
        if secondLast.value == 0x0D && last.value == 0x0A {
            return String(scalars.dropLast(2))
        }
    }
    if let last = scalars.last {
        if last.value == 0x0A || last.value == 0x0D {
            return String(scalars.dropLast(1))
        }
    }
    return line
}

func isSeparatorCluster(_ cluster: String) -> Bool {
    cluster == " " || cluster == "\t"
}

func clusterAdvance(_ provider: any WidthProvider, _ cluster: String, _ atX: Double) -> Double {
    sanitizeWidth(provider.clusterWidth(of: cluster, atX: atX))
}

func sliceWidth(
    _ clusters: [GraphemeSlice],
    _ indexRange: Range<Int>,
    _ provider: any WidthProvider,
    _ atX: Double
) -> Double {
    var x = atX
    var total = 0.0
    for index in indexRange {
        let w = clusterAdvance(provider, clusters[index].text, x)
        x += w
        total += w
    }
    return total
}

func leadingIndentWidth(_ line: String, _ provider: any WidthProvider) -> Double {
    var x = 0.0
    for grapheme in splitGraphemes(line) {
        if !isSeparatorCluster(grapheme.text) { break }
        x += clusterAdvance(provider, grapheme.text, x)
    }
    return x
}

func wrapLineInto(_ line: String, _ config: WrapConfig, _ out: inout [Segment]) {
    let stripped = stripLineEnding(line)
    let maxWidth = config.effectiveWidth()
    let provider = config.provider
    let clusters = splitGraphemes(stripped)
    let lineLen = stripped.utf8.count

    let hasNonWs = stripped.utf8.contains { $0 != 0x20 && $0 != 0x09 }
    let indentWidth = leadingIndentWidth(stripped, provider)
    let contIndent: Double
    if config.preserveIndent && hasNonWs && indentWidth < maxWidth {
        contIndent = indentWidth
    } else {
        contIndent = 0.0
    }

    var rowStart = 0
    var rowIndent = 0.0
    var x = 0.0
    var hasWord = false
    var rowHasChar = false
    var pendingSep: Range<Int>? = nil
    var pendingSepIndexes: Range<Int>? = nil

    var ci = 0
    while ci < clusters.count {
        let cluster = clusters[ci]
        if isSeparatorCluster(cluster.text) {
            let sepStartIndex = ci
            let sepStart = cluster.byteStart
            while ci < clusters.count && isSeparatorCluster(clusters[ci].text) {
                ci += 1
            }
            let end = ci < clusters.count ? clusters[ci].byteStart : lineLen
            pendingSep = sepStart..<end
            pendingSepIndexes = sepStartIndex..<ci
        } else {
            let wordStartIndex = ci
            let wordStart = cluster.byteStart
            while ci < clusters.count && !isSeparatorCluster(clusters[ci].text) {
                ci += 1
            }
            let end = ci < clusters.count ? clusters[ci].byteStart : lineLen
            let word = wordStart..<end
            let wordIndexes = wordStartIndex..<ci
            let sepRange = pendingSep
            let sepIndexes = pendingSepIndexes
            pendingSep = nil
            pendingSepIndexes = nil
            let sepW = sepIndexes.map { sliceWidth(clusters, $0, provider, x) } ?? 0.0

            if hasWord
                && x + sepW + sliceWidth(clusters, wordIndexes, provider, x + sepW) > maxWidth
            {
                out.append(
                    Segment(
                        byteRange: rowStart..<word.lowerBound,
                        indentWidth: rowIndent,
                        width: x
                    )
                )
                rowStart = word.lowerBound
                rowIndent = contIndent
                x = contIndent
                rowHasChar = false
                hasWord = false
            } else if !hasWord, let sepIdx = sepIndexes, x + sepW > maxWidth {
                for index in sepIdx {
                    let grapheme = clusters[index]
                    let byte = grapheme.byteStart
                    let w = clusterAdvance(provider, grapheme.text, x)
                    if x + w > maxWidth && rowHasChar {
                        out.append(
                            Segment(
                                byteRange: rowStart..<byte,
                                indentWidth: rowIndent,
                                width: x
                            )
                        )
                        rowStart = byte
                        rowIndent = contIndent
                        x = contIndent
                    }
                    x += w
                    rowHasChar = true
                }
            } else if let r = sepRange {
                x += sepW
                if !r.isEmpty {
                    rowHasChar = true
                }
            }

            for index in wordIndexes {
                let grapheme = clusters[index]
                let byte = grapheme.byteStart
                let w = clusterAdvance(provider, grapheme.text, x)
                if x + w > maxWidth && rowHasChar {
                    out.append(
                        Segment(
                            byteRange: rowStart..<byte,
                            indentWidth: rowIndent,
                            width: x
                        )
                    )
                    rowStart = byte
                    rowIndent = contIndent
                    x = contIndent
                }
                x += w
                rowHasChar = true
                hasWord = true
            }
        }
    }

    if pendingSep != nil, let sepIndexes = pendingSepIndexes {
        if hasWord {
            let sepW = sliceWidth(clusters, sepIndexes, provider, x)
            if x + sepW <= maxWidth {
                x += sepW
            }
        } else {
            for index in sepIndexes {
                let grapheme = clusters[index]
                let byte = grapheme.byteStart
                let w = clusterAdvance(provider, grapheme.text, x)
                if x + w > maxWidth && rowHasChar {
                    out.append(
                        Segment(
                            byteRange: rowStart..<byte,
                            indentWidth: rowIndent,
                            width: x
                        )
                    )
                    rowStart = byte
                    rowIndent = contIndent
                    x = contIndent
                }
                x += w
                rowHasChar = true
            }
        }
    }

    out.append(
        Segment(byteRange: rowStart..<lineLen, indentWidth: rowIndent, width: x)
    )
}
