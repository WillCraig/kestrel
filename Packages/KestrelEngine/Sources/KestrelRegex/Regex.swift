// KestrelRegex public API: compile a Rust-`regex` dialect subset pattern
// with the Blood engine, search with Unicode scalar offsets, and expand
// `$1`/`${name}`/`$0`/`$$` replacement templates.

import KestrelRegexBlood

public struct Regex: Sendable {
    /// The original pattern string.
    public let pattern: String
    /// Compile options (inline flags in the pattern apply on top of these).
    public let options: RegexOptions
    /// Number of capturing groups, excluding group 0 (the whole match).
    public let captureCount: Int
    /// Named capturing groups: name -> group index (>= 1).
    public let captureNames: [String: Int]

    /// Flat compiled program words produced by the Blood compiler.
    private let program: [UInt64]

    /// Compiles `pattern`. Default options include `.multiLine`, matching
    /// the editor's `RegexBuilder::multi_line(true)` usage.
    public init(_ pattern: String, options: RegexOptions = .defaultOptions) throws {
        try self.init(pattern: pattern, options: options)
    }

    /// Compiles `pattern`. Default options include `.multiLine`.
    public init(pattern: String, options: RegexOptions = .defaultOptions) throws {
        let patternBytes = Array(pattern.utf8)
        var err = [UInt8](repeating: 0, count: 512)
        var words = [UInt64](repeating: 0, count: max(64, patternBytes.count * 8 + 64))
        func compileOnce() -> UInt64 {
            patternBytes.withUnsafeBufferPointer { pb -> UInt64 in
                err.withUnsafeMutableBufferPointer { eb -> UInt64 in
                    words.withUnsafeMutableBufferPointer { wb -> UInt64 in
                        kestrel_regex_compile(
                            pb.baseAddress,
                            pb.count,
                            UInt32(options.rawValue),
                            wb.baseAddress,
                            wb.count,
                            eb.baseAddress,
                            eb.count
                        )
                    }
                }
            }
        }
        var needed = compileOnce()
        if needed == 0 {
            let length = err.firstIndex(of: 0) ?? err.count
            let message = String(decoding: err[0..<length], as: UTF8.self)
            throw RegexError.invalidPattern(message.isEmpty ? "invalid pattern" : message)
        }
        if needed > UInt64(words.count) {
            words = [UInt64](repeating: 0, count: Int(needed))
            needed = compileOnce()
            if needed == 0 {
                let length = err.firstIndex(of: 0) ?? err.count
                let message = String(decoding: err[0..<length], as: UTF8.self)
                throw RegexError.invalidPattern(message.isEmpty ? "invalid pattern" : message)
            }
        }
        self.pattern = pattern
        self.options = options
        self.program = words
        self.captureCount = Int(program[1])
        self.captureNames = Regex.decodeNames(from: program)
    }

    /// Capture group index for a named group, or `nil` if unknown.
    public func captureIndex(named name: String) -> Int? {
        captureNames[name]
    }

    /// Finds the leftmost-first match in `text` starting at scalar offset
    /// `from` (clamped to `0...scalarCount`). Context before `from` is
    /// still visible to `^`, `$`, `\b` and the other anchors.
    public func find(in text: String, from: Int? = nil) -> RegexMatch? {
        let target = from ?? 0
        return withUTF8Bytes(text) { bytes in
            let (byte, scalar) = byteOffsetForScalar(bytes: bytes, target: target)
            var slots = [UInt64](repeating: 0, count: 2 * (captureCount + 1))
            guard rawSearch(bytes: bytes, fromByte: byte, fromScalar: scalar, slots: &slots) else {
                return nil
            }
            return makeMatch(bytes: bytes, slots: slots)
        }
    }

    /// Whether the pattern matches anywhere in `text`.
    public func isMatch(in text: String) -> Bool {
        withUTF8Bytes(text) { bytes in
            var slots = [UInt64](repeating: 0, count: 2 * (captureCount + 1))
            return rawSearch(bytes: bytes, fromByte: 0, fromScalar: 0, slots: &slots)
        }
    }

    /// Lazily yields non-overlapping matches with `Regex::find_iter`
    /// semantics (zero-length advance + post-non-empty suppression).
    public func findIter(in text: String, from: Int? = nil) -> RegexMatchIterator {
        let bytes = Array(text.utf8)
        let (byte, scalar) = byteOffsetForScalar(bytes: bytes, target: from ?? 0)
        return RegexMatchIterator(regex: self, bytes: bytes, atScalar: scalar, atByte: byte)
    }

    /// Collects every non-overlapping match with `Regex::find_iter`
    /// semantics.
    public func findAll(in text: String) -> [RegexMatch] {
        var matches: [RegexMatch] = []
        var iterator = findIter(in: text)
        while let match = iterator.next() {
            matches.append(match)
        }
        return matches
    }

    /// Replaces every non-overlapping match with `template` expanded using
    /// the Rust `regex` replacement rules (`$1`, `${name}`, `$0`, `$$`).
    public func replaceAll(in text: String, with template: String) -> String {
        let bytes = Array(text.utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count)
        let parts = parseReplacementTemplate(template)
        var cursor = 0
        var iterator = RegexMatchIterator(regex: self, bytes: bytes, atScalar: 0, atByte: 0)
        while let (match, startByte, endByte) = iterator.nextWithBytes() {
            if cursor < startByte {
                output.append(contentsOf: bytes[cursor..<startByte])
            }
            appendExpansion(parts: parts, match: match, to: &output)
            cursor = endByte
        }
        if cursor < bytes.count {
            output.append(contentsOf: bytes[cursor..<bytes.count])
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Expands a replacement template for `match` using the Rust `regex`
    /// crate's interpolation rules:
    /// - `$$` is a literal `$`.
    /// - `$0` is the whole match; `$1`, `$name` (longest `[0-9A-Za-z_]...`)
    ///   and `${name}` refer to capture groups.
    /// - Unknown groups/indices expand to the empty string.
    /// - A `$` that is not followed by a valid reference is a literal `$`.
    public func expandReplacement(template: String, match: RegexMatch) -> String {
        var output = [UInt8]()
        appendExpansion(parts: parseReplacementTemplate(template), match: match, to: &output)
        return String(decoding: output, as: UTF8.self)
    }

    /// Escapes all regex meta characters in `literal` so it matches the
    /// exact literal text.
    public static func escape(_ literal: String) -> String {
        var output = String()
        for scalar in literal.unicodeScalars {
            switch scalar.value {
            case 0x5C, 0x2E, 0x2B, 0x2A, 0x3F, 0x28, 0x29, 0x7C,
                 0x5B, 0x5D, 0x7B, 0x7D, 0x5E, 0x24, 0x23, 0x26, 0x2D, 0x7E:
                output.unicodeScalars.append(Unicode.Scalar(0x5C)!)
                output.unicodeScalars.append(scalar)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    // MARK: - Internal

    func rawSearch(bytes: [UInt8], fromByte: Int, fromScalar: Int, slots: inout [UInt64]) -> Bool {
        bytes.withUnsafeBufferPointer { bb in
            rawSearch(bytes: bb, fromByte: fromByte, fromScalar: fromScalar, slots: &slots)
        }
    }

    func rawSearch(
        bytes: UnsafeBufferPointer<UInt8>,
        fromByte: Int,
        fromScalar: Int,
        slots: inout [UInt64]
    ) -> Bool {
        let status = program.withUnsafeBufferPointer { pb -> Int32 in
            slots.withUnsafeMutableBufferPointer { sb -> Int32 in
                kestrel_regex_search(
                    pb.baseAddress,
                    pb.count,
                    bytes.baseAddress,
                    bytes.count,
                    UInt64(fromByte),
                    UInt64(fromScalar),
                    sb.baseAddress,
                    sb.count
                )
            }
        }
        return status == 1
    }

    func makeMatch<C: RandomAccessCollection>(bytes: C, slots: [UInt64]) -> RegexMatch where C.Element == UInt8, C.Index == Int {
        func unpackByte(_ slot: UInt64) -> Int {
            Int(slot & 0xFFFF_FFFF)
        }
        func unpackScalar(_ slot: UInt64) -> Int {
            Int(slot >> 32)
        }
        func sliceText(_ byteStart: Int, _ byteEnd: Int) -> String {
            if byteStart >= byteEnd || byteStart < 0 || byteEnd > bytes.count { return "" }
            return String(decoding: bytes[byteStart..<byteEnd], as: UTF8.self)
        }
        let start = unpackScalar(slots[0])
        let end = unpackScalar(slots[1])
        let startByte = unpackByte(slots[0])
        let endByte = unpackByte(slots[1])
        let wholeText = sliceText(startByte, endByte)
        var captures = [RegexCapture?](repeating: nil, count: captureCount + 1)
        captures[0] = RegexCapture(start: start, end: end, text: wholeText)
        if captureCount > 0 {
            for group in 1...captureCount {
                let slotStart = 2 * group
                let slotEnd = slotStart + 1
                if slotStart >= slots.count || slotEnd >= slots.count { continue }
                let valueStart = slots[slotStart]
                let valueEnd = slots[slotEnd]
                if valueStart == UInt64.max || valueEnd == UInt64.max { continue }
                let captureStart = unpackScalar(valueStart)
                let captureEnd = unpackScalar(valueEnd)
                let captureStartByte = unpackByte(valueStart)
                let captureEndByte = unpackByte(valueEnd)
                if captureStart >= 0 && captureEnd >= captureStart && captureEndByte <= bytes.count {
                    captures[group] = RegexCapture(
                        start: captureStart,
                        end: captureEnd,
                        text: sliceText(captureStartByte, captureEndByte)
                    )
                }
            }
        }
        var named: [String: RegexCapture] = [:]
        for (name, group) in captureNames {
            if group >= 0 && group < captures.count, let capture = captures[group] {
                named[name] = capture
            }
        }
        return RegexMatch(
            start: start,
            end: end,
            text: wholeText,
            captures: captures,
            named: named
        )
    }

    private static func decodeNames(from words: [UInt64]) -> [String: Int] {
        let count = Int(words[5])
        var offset = Int(words[6])
        var names: [String: Int] = [:]
        var i = 0
        while i < count && offset + 1 < words.count {
            let index = Int(words[offset])
            let byteLength = Int(words[offset + 1])
            offset += 2
            let wordCount = (byteLength + 7) / 8
            var bytes = [UInt8]()
            bytes.reserveCapacity(byteLength)
            var w = 0
            while w < wordCount && offset < words.count {
                let packed = words[offset]
                var j = 0
                while j < 8 && bytes.count < byteLength {
                    bytes.append(UInt8((packed >> UInt64(j * 8)) & 0xFF))
                    j += 1
                }
                w += 1
                offset += 1
            }
            names[String(decoding: bytes, as: UTF8.self)] = index
            i += 1
        }
        return names
    }

    private func appendExpansion(parts: [ReplacementPart], match: RegexMatch, to output: inout [UInt8]) {
        for part in parts {
            switch part {
            case .literal(let text):
                output.append(contentsOf: text.utf8)
            case .group(let index):
                if let text = match[index]?.text {
                    output.append(contentsOf: text.utf8)
                }
            case .named(let name):
                if let text = match[name]?.text {
                    output.append(contentsOf: text.utf8)
                }
            }
        }
    }
}

private enum ReplacementPart {
    case literal(String)
    case group(Int)
    case named(String)
}

private func parseReplacementTemplate(_ template: String) -> [ReplacementPart] {
    let scalars = Array(template.unicodeScalars)
    let count = scalars.count
    var parts: [ReplacementPart] = []
    var literalStart = 0
    var index = 0
    func flushLiteral(_ end: Int) {
        if literalStart < end {
            parts.append(.literal(scalarSliceString(scalars, literalStart, end)))
        }
    }
    while index < count {
        if scalars[index].value != 0x24 {
            index += 1
            continue
        }
        if index + 1 >= count {
            index += 1
            continue
        }
        if scalars[index + 1].value == 0x24 { // "$$"
            flushLiteral(index)
            parts.append(.literal("$"))
            index += 2
            literalStart = index
            continue
        }
        if scalars[index + 1].value == 0x7B { // "${"
            flushLiteral(index)
            var close = index + 2
            while close < count && scalars[close].value != 0x7D {
                close += 1
            }
            if close < count {
                let reference = scalarSliceString(scalars, index + 2, close)
                appendReference(reference, to: &parts)
                index = close + 1
                literalStart = index
                continue
            }
            parts.append(.literal("$"))
            index += 1
            literalStart = index
            continue
        }
        var end = index + 1
        while end < count && isReplacementNameScalar(scalars[end]) {
            end += 1
        }
        if end == index + 1 {
            index += 1
            continue
        }
        flushLiteral(index)
        let reference = scalarSliceString(scalars, index + 1, end)
        appendReference(reference, to: &parts)
        index = end
        literalStart = index
    }
    flushLiteral(count)
    return parts
}

private func appendReference(_ reference: String, to parts: inout [ReplacementPart]) {
    if !reference.isEmpty && reference.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) {
        if let group = Int(reference) {
            parts.append(.group(group))
        }
    } else {
        parts.append(.named(reference))
    }
}

private func isReplacementNameScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    return (v >= 0x30 && v <= 0x39)
        || (v >= 0x41 && v <= 0x5A)
        || (v >= 0x61 && v <= 0x7A)
        || v == 0x5F
}

@inline(__always)
func withUTF8Bytes<R>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
    if let result = text.utf8.withContiguousStorageIfAvailable({ body($0) }) {
        return result
    }
    return Array(text.utf8).withUnsafeBufferPointer(body)
}

func scalarSliceString(_ scalars: [Unicode.Scalar], _ start: Int, _ end: Int) -> String {
    guard start < end, start >= 0, end <= scalars.count else { return "" }
    var result = String()
    result.unicodeScalars.append(contentsOf: scalars[start..<end])
    return result
}
