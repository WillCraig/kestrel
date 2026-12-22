// .gitignore parsing and matching (ported from the shell's GitIgnore.swift;
// behavior matches gix's ignore matching for status).
import Foundation

public struct GitIgnorePattern: Equatable, Sendable {
    public var negated: Bool
    public var dirOnly: Bool
    public var anchored: Bool
    public var segments: [String]

    public init(negated: Bool, dirOnly: Bool, anchored: Bool, segments: [String]) {
        self.negated = negated
        self.dirOnly = dirOnly
        self.anchored = anchored
        self.segments = segments
    }

    public static func parse(line rawLine: String) -> GitIgnorePattern? {
        var line = rawLine
        while line.hasSuffix(" ") && !line.hasSuffix("\\ ") {
            line.removeLast()
        }
        if line.hasSuffix("\\ ") {
            line = String(line.dropLast(2)) + " "
        }
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        if line.hasPrefix("\\#") || line.hasPrefix("\\!") {
            line.removeFirst()
        }
        var negated = false
        if line.hasPrefix("!") {
            negated = true
            line.removeFirst()
        }
        var dirOnly = false
        if line.hasSuffix("/") {
            dirOnly = true
            line.removeLast()
        }
        var anchored = false
        if line.hasPrefix("/") {
            anchored = true
            line.removeFirst()
        } else if line.contains("/") {
            anchored = true
        }
        guard !line.isEmpty else { return nil }
        let segments = line.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !segments.isEmpty else { return nil }
        return GitIgnorePattern(
            negated: negated, dirOnly: dirOnly, anchored: anchored, segments: segments)
    }

    public func matches(path: String, isDirectory: Bool) -> Bool {
        let pathSegments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !pathSegments.isEmpty else { return false }
        for end in 1...pathSegments.count {
            let isPrefix = end < pathSegments.count
            if dirOnly && !isPrefix && !isDirectory { continue }
            let candidate = Array(pathSegments[..<end])
            if anchored {
                if Self.matchSegments(pattern: segments, path: candidate) { return true }
            } else {
                for start in 0..<candidate.count {
                    if Self.matchSegments(pattern: segments, path: Array(candidate[start...])) {
                        return true
                    }
                }
            }
        }
        return false
    }

    public static func matchSegments(pattern: [String], path: [String]) -> Bool {
        if pattern.isEmpty { return path.isEmpty }
        if pattern[0] == "**" {
            if pattern.count == 1 { return true }
            let rest = Array(pattern.dropFirst())
            for skip in 0...path.count {
                if matchSegments(pattern: rest, path: Array(path.dropFirst(skip))) { return true }
            }
            return false
        }
        guard let first = path.first, matchSegment(pattern[0], first) else { return false }
        return matchSegments(pattern: Array(pattern.dropFirst()), path: Array(path.dropFirst()))
    }

    public static func matchSegment(_ pattern: String, _ value: String) -> Bool {
        let p = Array(pattern)
        let v = Array(value)
        var pi = 0
        var vi = 0
        var starPosition = -1
        var starValuePosition = 0
        while vi < v.count {
            if pi < p.count, p[pi] == "*" {
                starPosition = pi
                starValuePosition = vi
                pi += 1
                continue
            }
            if pi < p.count, let next = singleCharMatch(p, at: pi, char: v[vi]) {
                pi = next
                vi += 1
                continue
            }
            if starPosition >= 0 {
                pi = starPosition + 1
                starValuePosition += 1
                vi = starValuePosition
                continue
            }
            return false
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    private static func singleCharMatch(_ pattern: [Character], at index: Int, char: Character) -> Int? {
        let token = pattern[index]
        if token == "?" { return index + 1 }
        if token == "[" {
            var scan = index + 1
            if scan < pattern.count && (pattern[scan] == "!" || pattern[scan] == "^") {
                scan += 1
            }
            if scan < pattern.count && pattern[scan] == "]" { scan += 1 }
            while scan < pattern.count && pattern[scan] != "]" { scan += 1 }
            guard scan < pattern.count else {
                return char == "[" ? index + 1 : nil
            }
            return classContains(pattern: pattern, tokenIndex: index, char: char) ? scan + 1 : nil
        }
        return token == char ? index + 1 : nil
    }

    public static func classContains(pattern: [Character], tokenIndex: Int, char: Character) -> Bool {
        var scan = tokenIndex + 1
        var negated = false
        if scan < pattern.count && (pattern[scan] == "!" || pattern[scan] == "^") {
            negated = true
            scan += 1
        }
        var found = false
        var previous: Character?
        while scan < pattern.count && pattern[scan] != "]" {
            let current = pattern[scan]
            if current == "-", let low = previous,
               scan + 1 < pattern.count, pattern[scan + 1] != "]" {
                let high = pattern[scan + 1]
                if low <= char && char <= high { found = true }
                previous = nil
                scan += 2
                continue
            }
            if current == char { found = true }
            previous = current
            scan += 1
        }
        return negated ? !found : found
    }
}

public struct GitIgnoreStack: Equatable, Sendable {
    public struct Layer: Equatable, Sendable {
        public var base: String
        public var patterns: [GitIgnorePattern]

        public init(base: String, patterns: [GitIgnorePattern]) {
            self.base = base
            self.patterns = patterns
        }
    }

    public var layers: [Layer]

    public init(layers: [Layer] = []) {
        self.layers = layers
    }

    public static func patterns(from text: String) -> [GitIgnorePattern] {
        text.components(separatedBy: "\n").compactMap { rawLine in
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            return GitIgnorePattern.parse(line: line)
        }
    }

    public var hasNegations: Bool {
        layers.contains { $0.patterns.contains(where: \.negated) }
    }

    public func isIgnored(path: String, isDirectory: Bool) -> Bool {
        var ignored = false
        for layer in layers {
            let relative: String
            if layer.base.isEmpty {
                relative = path
            } else if path == layer.base {
                relative = ""
            } else if path.hasPrefix(layer.base + "/") {
                relative = String(path.dropFirst(layer.base.count + 1))
            } else {
                continue
            }
            guard !relative.isEmpty else { continue }
            for pattern in layer.patterns {
                if pattern.matches(path: relative, isDirectory: isDirectory) {
                    ignored = !pattern.negated
                }
            }
        }
        return ignored
    }

    public func extended(base: String, gitignoreText: String?) -> GitIgnoreStack {
        guard let gitignoreText, !gitignoreText.isEmpty else { return self }
        var copy = self
        copy.layers.append(Layer(base: base, patterns: Self.patterns(from: gitignoreText)))
        return copy
    }
}
