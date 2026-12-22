// KestrelRegex public API: compile a Rust-`regex` dialect subset pattern
// into linear-time bytecode, search with Unicode scalar offsets, and
// expand `$1`/`${name}`/`$0`/`$$` replacement templates.

public struct Regex: Sendable {
    /// The original pattern string.
    public let pattern: String
    /// Compile options (inline flags in the pattern apply on top of these).
    public let options: RegexOptions
    /// Number of capturing groups, excluding group 0 (the whole match).
    public let captureCount: Int
    /// Named capturing groups: name -> group index (>= 1).
    public let captureNames: [String: Int]

    private let program: CompiledProgram

    /// Compiles `pattern`. Default options include `.multiLine`, matching
    /// the editor's `RegexBuilder::multi_line(true)` usage.
    public init(_ pattern: String, options: RegexOptions = .defaultOptions) throws {
        try self.init(pattern: pattern, options: options)
    }

    /// Compiles `pattern`. Default options include `.multiLine`.
    public init(pattern: String, options: RegexOptions = .defaultOptions) throws {
        let parser = RegexParser(pattern: pattern, options: options)
        let parsed = try parser.parse()
        var compiler = BytecodeCompiler(captureCount: parsed.captureCount)
        let program = try compiler.compile(parsed.ast)
        self.pattern = pattern
        self.options = options
        self.captureCount = parsed.captureCount
        self.captureNames = parsed.captureNames
        self.program = program
    }

    /// Capture group index for a named group, or `nil` if unknown.
    public func captureIndex(named name: String) -> Int? {
        captureNames[name]
    }

    /// Finds the leftmost-first match in `text` starting at scalar offset
    /// `from` (clamped to `0...scalarCount`). Context before `from` is
    /// still visible to `^`, `$`, `\b` and the other anchors.
    public func find(in text: String, from: Int? = nil) -> RegexMatch? {
        let scalars = Array(text.unicodeScalars)
        guard let slots = rawSearch(scalars: scalars, from: from ?? 0) else {
            return nil
        }
        return makeMatch(slots: slots, scalars: scalars)
    }

    /// Whether the pattern matches anywhere in `text`.
    public func isMatch(in text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        return rawSearch(scalars: scalars, from: 0) != nil
    }

    /// Lazily yields non-overlapping matches with `Regex::find_iter`
    /// semantics (zero-length advance + post-non-empty suppression).
    public func findIter(in text: String, from: Int? = nil) -> RegexMatchIterator {
        let scalars = Array(text.unicodeScalars)
        return RegexMatchIterator(regex: self, scalars: scalars, from: from ?? 0)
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
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        var output = String()
        var cursor = 0
        var iterator = RegexMatchIterator(regex: self, scalars: scalars, from: 0)
        while let match = iterator.next() {
            if cursor < match.start {
                output += scalarSliceString(scalars, cursor, match.start)
            }
            output += expandReplacement(template: template, match: match)
            cursor = match.end
        }
        if cursor < n {
            output += scalarSliceString(scalars, cursor, n)
        }
        return output
    }

    /// Expands a replacement template for `match` using the Rust `regex`
    /// crate's interpolation rules:
    /// - `$$` is a literal `$`.
    /// - `$0` is the whole match; `$1`, `$name` (longest `[0-9A-Za-z_]...`)
    ///   and `${name}` refer to capture groups.
    /// - Unknown groups/indices expand to the empty string.
    /// - A `$` that is not followed by a valid reference is a literal `$`.
    public func expandReplacement(template: String, match: RegexMatch) -> String {
        let scalars = Array(template.unicodeScalars)
        let count = scalars.count
        var output = String()
        var index = 0
        while index < count {
            if scalars[index].value != 0x24 { // '$'
                let start = index
                while index < count && scalars[index].value != 0x24 {
                    index += 1
                }
                output += scalarSliceString(scalars, start, index)
                continue
            }
            // At '$'.
            if index + 1 >= count {
                output.unicodeScalars.append(scalars[index])
                index += 1
                continue
            }
            if scalars[index + 1].value == 0x24 { // "$$"
                output.unicodeScalars.append(scalars[index])
                index += 2
                continue
            }
            if scalars[index + 1].value == 0x7B { // "${"
                var close = index + 2
                while close < count && scalars[close].value != 0x7D { // '}'
                    close += 1
                }
                if close < count {
                    let reference = scalarSliceString(scalars, index + 2, close)
                    if let text = captureText(forReference: reference, in: match) {
                        output += text
                    }
                    index = close + 1
                    continue
                }
                // Unclosed brace: not a capture reference; '$' is literal.
                output.unicodeScalars.append(scalars[index])
                index += 1
                continue
            }
            var end = index + 1
            while end < count && isReplacementNameScalar(scalars[end]) {
                end += 1
            }
            if end == index + 1 {
                output.unicodeScalars.append(scalars[index])
                index += 1
                continue
            }
            let reference = scalarSliceString(scalars, index + 1, end)
            if let text = captureText(forReference: reference, in: match) {
                output += text
            }
            index = end
        }
        return output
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

    func rawSearch(scalars: [Unicode.Scalar], from: Int) -> [Int]? {
        PikeVM(program: program, scalars: scalars).search(from: from)
    }

    func makeMatch(slots: [Int], scalars: [Unicode.Scalar]) -> RegexMatch {
        let n = scalars.count
        let rawStart = slots.count > 0 ? slots[0] : 0
        let rawEnd = slots.count > 1 ? slots[1] : rawStart
        let start = min(max(rawStart, 0), n)
        let end = min(max(rawEnd, start), n)
        let wholeText = scalarSliceString(scalars, start, end)
        var captures = [RegexCapture?](repeating: nil, count: captureCount + 1)
        captures[0] = RegexCapture(start: start, end: end, text: wholeText)
        if captureCount > 0 {
            for group in 1...captureCount {
                let slotStartIndex = 2 * group
                let slotEndIndex = 2 * group + 1
                guard slotEndIndex < slots.count else { continue }
                let slotStart = slots[slotStartIndex]
                let slotEnd = slots[slotEndIndex]
                if slotStart >= 0 && slotEnd >= slotStart && slotEnd <= n {
                    let clampedStart = min(max(slotStart, 0), n)
                    let clampedEnd = min(max(slotEnd, clampedStart), n)
                    captures[group] = RegexCapture(
                        start: clampedStart,
                        end: clampedEnd,
                        text: scalarSliceString(scalars, clampedStart, clampedEnd)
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

    private func captureText(forReference reference: String, in match: RegexMatch) -> String? {
        if !reference.isEmpty && reference.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) {
            guard let group = Int(reference) else { return nil }
            return match[group]?.text ?? ""
        }
        return match[reference]?.text ?? ""
    }

    private func isReplacementNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }
}

func scalarSliceString(_ scalars: [Unicode.Scalar], _ start: Int, _ end: Int) -> String {
    guard start < end, start >= 0, end <= scalars.count else { return "" }
    var result = String()
    result.unicodeScalars.append(contentsOf: scalars[start..<end])
    return result
}
