// Blood fallback highlighting (no tree-sitter grammar exists yet).
// The lexer lives in Blood (Packages/KestrelSyntaxBlood); spans map back
// onto the Swift Scope vocabulary by raw value.
import Foundation
import KestrelSyntaxBlood

/// Blood fallback lexer/highlighter (module `languages::blood`).
public enum Blood {
    /// Highlights Blood `source` with the fallback lexer.
    public static func highlight(_ source: [UInt8]) -> [HighlightSpan] {
        var counts: [Int64] = [0]
        var dummy: [Int64] = [0, 0, 0]
        source.withUnsafeBufferPointer { src in
            counts.withUnsafeMutableBufferPointer { cnt in
                dummy.withUnsafeMutableBufferPointer { dm in
                    _ = kestrel_syntax_blood_highlight(src.baseAddress, src.count, dm.baseAddress, dm.count, cnt.baseAddress, cnt.count)
                }
            }
        }
        let spanCount = Int(counts[0])
        if spanCount <= 0 { return [] }
        var words = [Int64](repeating: 0, count: spanCount * 3)
        source.withUnsafeBufferPointer { src in
            counts.withUnsafeMutableBufferPointer { cnt in
                words.withUnsafeMutableBufferPointer { wp in
                    _ = kestrel_syntax_blood_highlight(src.baseAddress, src.count, wp.baseAddress, wp.count, cnt.baseAddress, cnt.count)
                }
            }
        }
        var spans: [HighlightSpan] = []
        spans.reserveCapacity(spanCount)
        for i in 0..<spanCount {
            let base = i * 3
            guard let scope = Scope(rawValue: UInt8(clamping: words[base + 2])) else { continue }
            spans.append(HighlightSpan(startByte: Int(words[base]), endByte: Int(words[base + 1]), scope: scope))
        }
        return spans
    }
}
