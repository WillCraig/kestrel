// Port of `core/crates/commands/src/keymap.rs`.
//
// Context-aware keymap: multi-stroke sequences, context predicates, layered
// bindings, JSON loading and the keystroke dispatcher state machine.

import Foundation

/// Conventional name for the context that is active while a text editor
/// surface has focus.
public let CTX_EDITOR = "editor"
/// Conventional name for the context active in the file finder.
public let CTX_FINDER = "finder"
/// Conventional name for the context active in a terminal surface.
public let CTX_TERMINAL = "terminal"
/// Conventional name for the context active in Vim normal mode.
public let CTX_VIM_NORMAL = "vim-normal"
/// Conventional name for the context active in Vim insert mode.
public let CTX_VIM_INSERT = "vim-insert"
/// Conventional name for the context active in Vim characterwise visual mode.
public let CTX_VIM_VISUAL = "vim-visual"
/// Conventional name for the context active in Vim linewise visual mode.
public let CTX_VIM_VISUAL_LINE = "vim-visual-line"
/// Conventional name for the context active in Vim blockwise visual mode.
public let CTX_VIM_VISUAL_BLOCK = "vim-visual-block"
/// Conventional name for the context active in Vim replace mode.
public let CTX_VIM_REPLACE = "vim-replace"

private func loadKeymapResource(_ name: String) -> String {
    let bundle = Bundle.module
    let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "Resources")
        ?? bundle.url(forResource: name, withExtension: "json")
    guard let url, let data = try? Data(contentsOf: url) else {
        preconditionFailure("missing keymap resource: \(name).json")
    }
    return String(decoding: data, as: UTF8.self)
}

/// The shipped default keymap, loaded from the bundled `default.json` so the
/// bindings the tests exercise are byte-for-byte the bindings that ship. Mac
/// conventions for iPad hardware keyboards; see `Keymap.withDefaults`.
public let DEFAULT_KEYMAP_JSON: String = loadKeymapResource("default")

/// The shipped Vim-layer keymap, loaded from the bundled `vim.json`: only the
/// mode-exit keys (`escape`, `ctrl-[`) bound under the `vim-*` contexts.
public let VIM_KEYMAP_JSON: String = loadKeymapResource("vim")

/// How long a partially-typed chord stays pending before it expires. The
/// deadline slides forward on every stroke.
public let DEFAULT_CHORD_TIMEOUT: Duration = .milliseconds(1000)

/// Maximum number of keystrokes in a sequence. Chords longer than this are
/// rejected at parse time.
public let MAX_SEQUENCE_LEN: Int = 8

/// Monotonic clock instant used by `Dispatcher` deadlines.
public typealias Instant = ContinuousClock.Instant

/// Why key-sequence parsing failed.
public struct SequenceParseError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "invalid key sequence: \(message)"
    }

    public var errorDescription: String? { description }
}

/// A non-empty sequence of keystrokes: a single shortcut (`cmd-shift-p`) or a
/// chord (`cmd-k cmd-s`). Invariants (non-empty, length bounded by
/// `MAX_SEQUENCE_LEN`) are enforced by the constructors.
public struct KeySequence: Equatable, Hashable, Sendable, CustomStringConvertible {
    private let storage: [Keystroke]

    /// Parses a space-separated sequence such as `"cmd-k cmd-s"`. Runs of
    /// whitespace (including tabs) between strokes are ignored.
    ///
    /// Throws `SequenceParseError` for an empty sequence, a malformed
    /// keystroke, or more than `MAX_SEQUENCE_LEN` strokes.
    public static func parse(_ s: String) throws -> KeySequence {
        var strokes: [Keystroke] = []
        for token in s.split(whereSeparator: { $0.isWhitespace }) {
            let text = String(token)
            do {
                strokes.append(try Keystroke.parse(text))
            } catch {
                throw SequenceParseError("\(String(reflecting: text)): \(error)")
            }
        }
        return try KeySequence(strokes)
    }

    /// Creates a sequence from keystrokes.
    ///
    /// Throws `SequenceParseError` if the sequence is empty or longer than
    /// `MAX_SEQUENCE_LEN`.
    public init(_ strokes: [Keystroke]) throws {
        if strokes.isEmpty {
            throw SequenceParseError("sequence is empty")
        }
        if strokes.count > MAX_SEQUENCE_LEN {
            throw SequenceParseError(
                "sequence has \(strokes.count) strokes, maximum is \(MAX_SEQUENCE_LEN)"
            )
        }
        self.storage = strokes
    }

    /// Internal unchecked construction for sequences already validated.
    init(unchecked strokes: [Keystroke]) {
        self.storage = strokes
    }

    /// A single-stroke sequence.
    public static func single(_ stroke: Keystroke) -> KeySequence {
        KeySequence(unchecked: [stroke])
    }

    /// Creates a single-stroke sequence (Rust `From<Keystroke>`).
    public init(_ stroke: Keystroke) {
        self.storage = [stroke]
    }

    /// The keystrokes in order.
    public var asSlice: [Keystroke] { storage }

    /// The keystrokes in order.
    public var strokes: [Keystroke] { storage }

    /// Number of keystrokes. Always ≥ 1 by construction.
    public var len: Int { storage.count }

    /// Number of keystrokes. Always ≥ 1 by construction.
    public var count: Int { storage.count }

    /// Always `false` — sequences are non-empty by construction.
    public var isEmpty: Bool { storage.isEmpty }

    /// The first keystroke.
    public var first: Keystroke? { storage.first }

    /// The last keystroke.
    public var last: Keystroke? { storage.last }

    public subscript(index: Int) -> Keystroke {
        storage[index]
    }

    /// Whether `other` starts with this sequence (equal counts).
    public func isPrefix(of other: KeySequence) -> Bool {
        other.storage.starts(with: storage)
    }

    /// Whether `other` starts with this sequence and is strictly longer, i.e.
    /// this sequence is a pending prefix of a longer chord.
    public func isProperPrefix(of other: KeySequence) -> Bool {
        storage.count < other.storage.count && isPrefix(of: other)
    }

    /// Space-separated canonical keystroke spellings.
    public var description: String {
        storage.map { $0.description }.joined(separator: " ")
    }
}

/// The set of context names active at dispatch time, e.g. `editor` and
/// `vim-normal` together while Vim normal mode is on in an editor.
public struct Context: Equatable, Hashable, Sendable {
    private var active: Set<String>

    public init() {
        self.active = []
    }

    /// A context with a single active name.
    public static func with(_ name: String) -> Context {
        var ctx = Context()
        ctx.insert(name)
        return ctx
    }

    /// A context from a sequence of names.
    public static func fromNames<S: Sequence>(_ names: S) -> Context where S.Element == String {
        var ctx = Context()
        for name in names {
            ctx.insert(name)
        }
        return ctx
    }

    /// Activates a name. Returns `true` if it was not already active.
    @discardableResult
    public mutating func insert(_ name: String) -> Bool {
        active.insert(name).inserted
    }

    /// Deactivates a name. Returns `true` if it was active.
    @discardableResult
    public mutating func remove(_ name: String) -> Bool {
        active.remove(name) != nil
    }

    /// Whether a name is active.
    public func contains(_ name: String) -> Bool {
        active.contains(name)
    }

    /// Iterates over the active names.
    public var names: [String] { Array(active) }

    /// Number of active names.
    public var count: Int { active.count }

    /// Number of active names (Rust `len`).
    public var len: Int { active.count }

    /// Whether no names are active.
    public var isEmpty: Bool { active.isEmpty }
}

extension Context: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: String...) {
        self = Context.fromNames(elements)
    }
}

/// Why context-predicate parsing failed.
public struct PredicateParseError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "invalid context predicate: \(message)"
    }

    public var errorDescription: String? { description }
}

/// A boolean expression over context names guarding a binding.
///
/// Grammar (loosest binding first): `||`, then `&&`, then prefix `!`, then
/// parentheses or a bare context name.
public indirect enum Predicate: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// Matches every context.
    case always
    /// Matches no context.
    case never
    /// Matches when the named context is active.
    case context(String)
    /// Logical negation.
    case not(Predicate)
    /// Logical conjunction.
    case and(Predicate, Predicate)
    /// Logical disjunction.
    case or(Predicate, Predicate)

    /// Parses a predicate expression.
    public static func parse(_ s: String) throws -> Predicate {
        var parser = PredicateParser(src: s)
        let predicate = try parser.parseOr()
        parser.skipWs()
        if parser.pos != parser.chars.count {
            throw parser.error("unexpected trailing input")
        }
        return predicate
    }

    /// Whether this predicate matches every context.
    public var isAlways: Bool {
        if case .always = self { return true }
        return false
    }

    /// Evaluates the predicate against a context.
    public func evaluate(_ ctx: Context) -> Bool {
        switch self {
        case .always:
            return true
        case .never:
            return false
        case .context(let name):
            return ctx.contains(name)
        case .not(let inner):
            return !inner.evaluate(ctx)
        case .and(let a, let b):
            return a.evaluate(ctx) && b.evaluate(ctx)
        case .or(let a, let b):
            return a.evaluate(ctx) || b.evaluate(ctx)
        }
    }

    /// Number of context names mentioned. Used as the specificity tie-breaker
    /// in dispatch: more names = more specific = wins.
    public var specificity: Int {
        switch self {
        case .always, .never:
            return 0
        case .context:
            return 1
        case .not(let inner):
            return inner.specificity
        case .and(let a, let b), .or(let a, let b):
            return a.specificity + b.specificity
        }
    }

    /// Conservative overlap test used for conflict reporting: returns `false`
    /// only for obviously disjoint predicates (`never`, or a negation against
    /// the exact expression it negates). Everything else is assumed to be
    /// satisfiable simultaneously.
    public func overlaps(_ other: Predicate) -> Bool {
        if self == .never || other == .never { return false }
        if case .not(let inner) = self { return inner != other }
        if case .not(let inner) = other { return inner != self }
        return true
    }

    public var description: String {
        switch self {
        case .always:
            return "true"
        case .never:
            return "false"
        case .context(let name):
            return name
        case .not(let inner):
            switch inner {
            case .and, .or:
                return "!(\(inner))"
            default:
                return "!\(inner)"
            }
        case .and(let a, let b):
            return predicateAndOperand(a) + " && " + predicateAndOperand(b)
        case .or(let a, let b):
            return "\(a) || \(b)"
        }
    }
}

private func predicateAndOperand(_ p: Predicate) -> String {
    if case .or = p {
        return "(\(p))"
    }
    return p.description
}

private struct PredicateParser {
    let chars: [Unicode.Scalar]
    let src: String
    var pos: Int = 0

    init(src: String) {
        self.src = src
        self.chars = Array(src.unicodeScalars)
    }

    func error(_ what: String) -> PredicateParseError {
        PredicateParseError("\(what) at column \(pos + 1) in \(String(reflecting: src))")
    }

    func peek() -> Unicode.Scalar? {
        chars.indices.contains(pos) ? chars[pos] : nil
    }

    mutating func skipWs() {
        while let c = peek(), c.properties.isWhitespace {
            pos += 1
        }
    }

    mutating func eat(_ literal: String) -> Bool {
        let lit = Array(literal.unicodeScalars)
        if chars.count - pos >= lit.count && Array(chars[pos..<(pos + lit.count)]) == lit {
            pos += lit.count
            return true
        }
        return false
    }

    static func isAsciiAlphabetic(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }

    static func isAsciiAlphanumeric(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }

    mutating func parseOr() throws -> Predicate {
        var left = try parseAnd()
        while true {
            skipWs()
            if eat("||") {
                let right = try parseAnd()
                left = .or(left, right)
            } else if let p = peek(), p == "|" {
                throw error("expected '||'")
            } else {
                return left
            }
        }
    }

    mutating func parseAnd() throws -> Predicate {
        var left = try parseUnary()
        while true {
            skipWs()
            if eat("&&") {
                let right = try parseUnary()
                left = .and(left, right)
            } else if let p = peek(), p == "&" {
                throw error("expected '&&'")
            } else {
                return left
            }
        }
    }

    mutating func parseUnary() throws -> Predicate {
        skipWs()
        if let p = peek(), p == "!" {
            pos += 1
            return .not(try parseUnary())
        }
        return try parsePrimary()
    }

    mutating func parsePrimary() throws -> Predicate {
        skipWs()
        guard let c = peek() else {
            throw error("expected a context name, '!', or '('")
        }
        if c == "(" {
            pos += 1
            let inner = try parseOr()
            skipWs()
            if peek() != ")" {
                throw error("expected ')'")
            }
            pos += 1
            return inner
        }
        if PredicateParser.isAsciiAlphabetic(c) || c == "_" {
            return parseIdent()
        }
        throw error("expected a context name, '!', or '('")
    }

    mutating func parseIdent() -> Predicate {
        let start = pos
        while let c = peek(),
              PredicateParser.isAsciiAlphanumeric(c) || c == "_" || c == "-" || c == "."
        {
            pos += 1
        }
        let name = String(String.UnicodeScalarView(chars[start..<pos]))
        switch name {
        case "true":
            return .always
        case "false":
            return .never
        default:
            return .context(name)
        }
    }
}

/// Why layer parsing failed.
public struct LayerParseError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "invalid keymap layer: \(message) (expected \"default\" or \"user\")"
    }

    public var errorDescription: String? { description }
}

/// Which keymap a binding comes from. User bindings override defaults.
public enum Layer: Equatable, Hashable, Comparable, Sendable {
    /// Shipped with Kestrel (or a default keymap file).
    case `default`
    /// The user's own keymap; wins over `Layer.default` at equal specificity.
    case user

    /// Parses `"default"` or `"user"` (trimmed, ASCII case-insensitive).
    public static func parse(_ s: String) throws -> Layer {
        switch asciiLowercased(commandsTrim(s)) {
        case "default":
            return .default
        case "user":
            return .user
        default:
            throw LayerParseError(String(reflecting: s))
        }
    }

    public static func < (lhs: Layer, rhs: Layer) -> Bool {
        lhs == .default && rhs == .user
    }
}

/// One key binding: a sequence fires a command when its predicate matches the
/// active context.
public struct Binding: Equatable, Hashable, Sendable {
    public let sequence: KeySequence
    public let command: CommandId
    public var predicate: Predicate
    public let layer: Layer
    /// Registration order within its keymap (later wins ties). `0` on a
    /// freshly constructed binding.
    public private(set) var order: Int

    /// A default-layer, unconditional binding.
    public init(_ sequence: KeySequence, _ command: String) {
        self.init(sequence: sequence, command: CommandId(command), predicate: .always, layer: .default, order: 0)
    }

    /// A default-layer, unconditional binding.
    public init(_ sequence: KeySequence, _ command: CommandId) {
        self.init(sequence: sequence, command: command, predicate: .always, layer: .default, order: 0)
    }

    init(sequence: KeySequence, command: CommandId, predicate: Predicate, layer: Layer, order: Int) {
        self.sequence = sequence
        self.command = command
        self.predicate = predicate
        self.layer = layer
        self.order = order
    }

    /// Guards the binding with a context predicate parsed from `when`.
    public func when(_ when: String) throws -> Binding {
        var copy = self
        copy.predicate = try Predicate.parse(when)
        return copy
    }

    /// Sets the predicate directly.
    public func withPredicate(_ predicate: Predicate) -> Binding {
        Binding(sequence: sequence, command: command, predicate: predicate, layer: layer, order: order)
    }

    /// Puts the binding in a layer.
    public func inLayer(_ layer: Layer) -> Binding {
        Binding(sequence: sequence, command: command, predicate: predicate, layer: layer, order: order)
    }

    func sameBinding(_ other: Binding) -> Bool {
        sequence == other.sequence
            && command == other.command
            && predicate == other.predicate
            && layer == other.layer
    }

    mutating func setOrder(_ newOrder: Int) {
        order = newOrder
    }
}

/// A same-layer clash found while inserting a binding: two different commands
/// bound to overlapping contexts for the same sequence. The later binding wins
/// at dispatch; the conflict is reported so keymap authors can spot the
/// ambiguity. User-over-default overrides are the expected way to rebind and
/// are *not* conflicts.
public struct Conflict: Equatable, Hashable, Sendable {
    /// The contested key sequence.
    public let sequence: KeySequence
    /// The command that was already bound.
    public let existingCommand: CommandId
    /// The command that was being inserted.
    public let incomingCommand: CommandId
    /// Layer of the existing binding.
    public let existingLayer: Layer
    /// Layer of the incoming binding.
    public let incomingLayer: Layer

    public init(
        sequence: KeySequence,
        existingCommand: CommandId,
        incomingCommand: CommandId,
        existingLayer: Layer,
        incomingLayer: Layer
    ) {
        self.sequence = sequence
        self.existingCommand = existingCommand
        self.incomingCommand = incomingCommand
        self.existingLayer = existingLayer
        self.incomingLayer = incomingLayer
    }
}

/// Outcome of a JSON keymap load.
public struct LoadReport: Equatable, Hashable, Sendable {
    /// Bindings actually inserted (exact duplicates are not counted).
    public var added: Int
    /// Bindings removed by negative (`-command`) entries.
    public var removed: Int
    /// Same-layer clashes detected while loading; see `Conflict`.
    public var conflicts: [Conflict]

    public init(added: Int = 0, removed: Int = 0, conflicts: [Conflict] = []) {
        self.added = added
        self.removed = removed
        self.conflicts = conflicts
    }

    /// Whether the load was clash-free.
    public var isClean: Bool { conflicts.isEmpty }
}

/// Why a JSON keymap load failed. Loads are atomic: on error the keymap is
/// unchanged.
public enum LoadError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    /// The input was not well-formed keymap JSON.
    case json(String)
    /// Binding `index` had an unparsable `keys` sequence.
    case invalidSequence(index: Int, message: String)
    /// Binding `index` had an unparsable `when` predicate.
    case invalidPredicate(index: Int, message: String)
    /// Binding `index` named an unknown `layer`.
    case invalidLayer(index: Int, message: String)
    /// Binding `index` had an empty (or bare `-`) `command`.
    case invalidCommand(index: Int, message: String)

    public var description: String {
        switch self {
        case .json(let message):
            return "invalid keymap JSON: \(message)"
        case .invalidSequence(let index, let message):
            return "binding \(index): invalid keys: \(message)"
        case .invalidPredicate(let index, let message):
            return "binding \(index): invalid when: \(message)"
        case .invalidLayer(let index, let message):
            return "binding \(index): invalid layer: \(message)"
        case .invalidCommand(let index, let message):
            return "binding \(index): invalid command: \(message)"
        }
    }

    public var errorDescription: String? { description }
}

/// A set of bindings with layered, context-aware resolution.
///
/// `Keymap` is pure data (no pending-stroke state): create a `Dispatcher` to
/// feed keystrokes. Resolution is a hash lookup by exact sequence plus the
/// documented precedence rules.
public struct Keymap: Sendable {
    private var bySequence: [KeySequence: [Binding]] = [:]
    /// Every proper prefix of every registered multi-stroke sequence.
    private var prefixes: Set<KeySequence> = []
    private var nextOrder: Int = 0

    /// An empty keymap.
    public init() {}

    /// A keymap with Kestrel's built-in default bindings, loaded from the
    /// bundled `DEFAULT_KEYMAP_JSON`.
    public static func withDefaults() -> Keymap {
        var keymap = Keymap()
        do {
            let report = try keymap.loadJson(DEFAULT_KEYMAP_JSON, layer: .default)
            assert(report.isClean, "default keymap must not conflict")
        } catch {
            preconditionFailure("embedded default keymap is invalid: \(error)")
        }
        return keymap
    }

    /// The default keymap plus the Vim layer (`VIM_KEYMAP_JSON`), for shells
    /// with Vim mode enabled.
    public static func withDefaultsAndVim() -> Keymap {
        var keymap = withDefaults()
        do {
            let report = try keymap.loadJson(VIM_KEYMAP_JSON, layer: .default)
            assert(report.isClean, "Vim layer must not conflict")
        } catch {
            preconditionFailure("embedded Vim keymap is invalid: \(error)")
        }
        return keymap
    }

    /// Inserts a binding, assigning it the next registration order.
    ///
    /// Returns the conflicts created (same sequence, same layer, overlapping
    /// predicates, different command). Inserting an exact duplicate of an
    /// existing binding is a no-op and reports nothing.
    @discardableResult
    public mutating func bind(_ binding: Binding) -> [Conflict] {
        insertBindingInner(binding).1
    }

    private mutating func insertBindingInner(_ binding: Binding) -> (Bool, [Conflict]) {
        var incoming = binding
        if let existing = bySequence[incoming.sequence] {
            if existing.contains(where: { $0.sameBinding(incoming) }) {
                return (false, [])
            }
        }
        var conflicts: [Conflict] = []
        if let existing = bySequence[incoming.sequence] {
            for e in existing {
                if e.layer == incoming.layer
                    && e.command != incoming.command
                    && e.predicate.overlaps(incoming.predicate)
                {
                    conflicts.append(
                        Conflict(
                            sequence: incoming.sequence,
                            existingCommand: e.command,
                            incomingCommand: incoming.command,
                            existingLayer: e.layer,
                            incomingLayer: incoming.layer
                        )
                    )
                }
            }
        }
        incoming.setOrder(nextOrder)
        nextOrder += 1
        bySequence[incoming.sequence, default: []].append(incoming)
        for i in 1..<incoming.sequence.count {
            let prefix = KeySequence(unchecked: Array(incoming.sequence.strokes[0..<i]))
            prefixes.insert(prefix)
        }
        return (true, conflicts)
    }

    /// Removes bindings for `sequence` + `command` in `layer`. Returns whether
    /// anything was removed.
    @discardableResult
    public mutating func unbind(_ sequence: KeySequence, _ command: CommandId, layer: Layer) -> Bool {
        removeBindings(sequence, command, layer, nil) > 0
    }

    private mutating func removeBindings(
        _ sequence: KeySequence,
        _ command: CommandId,
        _ layer: Layer,
        _ predicate: Predicate?
    ) -> Int {
        guard var list = bySequence[sequence] else { return 0 }
        let before = list.count
        list.removeAll { b in
            b.command == command && b.layer == layer && (predicate == nil || b.predicate == predicate!)
        }
        let removed = before - list.count
        if list.isEmpty {
            bySequence.removeValue(forKey: sequence)
        } else {
            bySequence[sequence] = list
        }
        return removed
    }

    /// Drops all bindings.
    public mutating func clear() {
        bySequence.removeAll()
        prefixes.removeAll()
    }

    /// All bindings, in registration order.
    public func bindings() -> [Binding] {
        var all: [Binding] = []
        for list in bySequence.values {
            all.append(contentsOf: list)
        }
        all.sort { $0.order < $1.order }
        return all
    }

    /// Bindings registered for exactly `sequence` (any layer/context).
    public func lookup(_ sequence: KeySequence) -> [Binding] {
        bySequence[sequence] ?? []
    }

    /// The winning binding for an exact sequence in `ctx`, if any, chosen by
    /// layer, then predicate specificity, then recency.
    public func resolve(_ sequence: KeySequence, context ctx: Context) -> Binding? {
        var best: Binding?
        for b in lookup(sequence) where b.predicate.evaluate(ctx) {
            if let current = best {
                if bindingPrecedenceLess(current, b) {
                    best = b
                }
            } else {
                best = b
            }
        }
        return best
    }

    private func bindingPrecedenceLess(_ a: Binding, _ b: Binding) -> Bool {
        if a.layer != b.layer { return a.layer < b.layer }
        if a.predicate.specificity != b.predicate.specificity {
            return a.predicate.specificity < b.predicate.specificity
        }
        return a.order < b.order
    }

    /// Whether any binding strictly extends `prefix` (within `MAX_SEQUENCE_LEN`)
    /// and its predicate matches `ctx` — i.e. whether typing `prefix` should
    /// enter the pending state.
    public func hasLongerMatching(_ prefix: KeySequence, context ctx: Context) -> Bool {
        if !prefixes.contains(prefix) {
            return false
        }
        for (seq, list) in bySequence {
            if prefix.isProperPrefix(of: seq) && list.contains(where: { $0.predicate.evaluate(ctx) }) {
                return true
            }
        }
        return false
    }

    /// Command ids bound here but absent from `registry`, de-duplicated and
    /// sorted. Useful after loading a user keymap.
    public func unregisteredCommands(in registry: CommandRegistry) -> [CommandId] {
        var unknown = Set<CommandId>()
        for list in bySequence.values {
            for binding in list where !registry.contains(binding.command) {
                unknown.insert(binding.command)
            }
        }
        return unknown.sorted()
    }

    /// Creates a dispatcher over this keymap.
    public func dispatcher() -> Dispatcher {
        Dispatcher(self)
    }

    /// Total number of bindings.
    public var bindingCount: Int {
        bySequence.values.reduce(0) { $0 + $1.count }
    }

    /// Number of distinct key sequences.
    public var sequenceCount: Int { bySequence.count }

    /// Whether no bindings are registered.
    public var isEmpty: Bool { bySequence.isEmpty }

    /// Loads bindings from JSON into `layer` (each entry may override with its
    /// own `"layer"`).
    ///
    /// Format: either an object `{"bindings": [ ... ]}` or a bare array. Each
    /// entry is `{"keys": "cmd-k cmd-s", "command": "editor.find", "when":
    /// "editor"}` where `when` is optional. A `command` starting with `-`
    /// removes matching bindings instead of adding one.
    ///
    /// The load is **atomic**: every entry is validated before any mutation,
    /// so a `LoadError` leaves the keymap unchanged. Same-layer clashes are not
    /// errors; they are collected into `LoadReport.conflicts`.
    @discardableResult
    public mutating func loadJson(_ json: String, layer: Layer = .default) throws -> LoadReport {
        let entries = try parseKeymapJson(json)

        enum LoadAction {
            case bind(Binding)
            case unbind(sequence: KeySequence, command: CommandId, predicate: Predicate?, layer: Layer)
        }

        // Validate everything before mutating (atomic load).
        var actions: [LoadAction] = []
        actions.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() {
            let sequence: KeySequence
            do {
                sequence = try KeySequence.parse(entry.keys)
            } catch let e as SequenceParseError {
                throw LoadError.invalidSequence(index: index, message: e.description)
            }
            let predicate: Predicate
            if let when = entry.when {
                do {
                    predicate = try Predicate.parse(when)
                } catch let e as PredicateParseError {
                    throw LoadError.invalidPredicate(index: index, message: e.description)
                }
            } else {
                predicate = .always
            }
            let entryLayer: Layer
            if let rawLayer = entry.layer {
                do {
                    entryLayer = try Layer.parse(rawLayer)
                } catch let e as LayerParseError {
                    throw LoadError.invalidLayer(index: index, message: e.description)
                }
            } else {
                entryLayer = layer
            }
            if entry.command.hasPrefix("-") {
                let removedId = String(entry.command.dropFirst())
                if removedId.isEmpty {
                    throw LoadError.invalidCommand(index: index, message: "command is a bare '-'")
                }
                actions.append(
                    .unbind(
                        sequence: sequence,
                        command: CommandId(removedId),
                        predicate: entry.when != nil ? predicate : nil,
                        layer: entryLayer
                    )
                )
            } else {
                if entry.command.isEmpty {
                    throw LoadError.invalidCommand(index: index, message: "command is empty")
                }
                actions.append(
                    .bind(
                        Binding(
                            sequence: sequence,
                            command: CommandId(entry.command),
                            predicate: predicate,
                            layer: entryLayer,
                            order: 0
                        )
                    )
                )
            }
        }

        var report = LoadReport()
        for action in actions {
            switch action {
            case .bind(let binding):
                let (inserted, conflicts) = insertBindingInner(binding)
                if inserted { report.added += 1 }
                report.conflicts.append(contentsOf: conflicts)
            case .unbind(let sequence, let command, let predicate, let entryLayer):
                let removedDefault = removeBindings(sequence, command, .default, predicate)
                let removed = removedDefault > 0
                    ? removedDefault
                    : removeBindings(sequence, command, entryLayer, predicate)
                report.removed += removed
            }
        }
        return report
    }

    /// Loads user-layer bindings from JSON; see `loadJson`.
    @discardableResult
    public mutating func loadUserJson(_ json: String) throws -> LoadReport {
        try loadJson(json, layer: .user)
    }
}

private struct BindingJSON {
    let keys: String
    let command: String
    let when: String?
    let layer: String?
}

private func parseKeymapJson(_ json: String) throws -> [BindingJSON] {
    let data = Data(json.utf8)
    let root: Any
    do {
        root = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
        throw LoadError.json(error.localizedDescription)
    }
    let rawEntries: [Any]
    if let dict = root as? [String: Any] {
        guard let bindings = dict["bindings"] as? [Any] else {
            throw LoadError.json("missing field `bindings`")
        }
        rawEntries = bindings
    } else if let list = root as? [Any] {
        rawEntries = list
    } else {
        throw LoadError.json("data did not match any variant of untagged enum KeymapJsonFile")
    }

    var entries: [BindingJSON] = []
    entries.reserveCapacity(rawEntries.count)
    for item in rawEntries {
        guard let obj = item as? [String: Any] else {
            throw LoadError.json("invalid keymap binding entry")
        }
        guard let keys = obj["keys"] as? String else {
            throw LoadError.json("missing or invalid field `keys`")
        }
        guard let command = obj["command"] as? String else {
            throw LoadError.json("missing or invalid field `command`")
        }
        func optionalString(_ name: String) throws -> String? {
            guard let value = obj[name] else { return nil }
            if value is NSNull { return nil }
            guard let text = value as? String else {
                throw LoadError.json("invalid field `\(name)`")
            }
            return text
        }
        let when = try optionalString("when")
        let layer = try optionalString("layer")
        entries.append(BindingJSON(keys: keys, command: command, when: when, layer: layer))
    }
    return entries
}

/// What a `Dispatcher` did with a keystroke (or a poll).
public enum DispatchOutcome: Equatable, Hashable, Sendable {
    /// A binding matched; fire this command now.
    case bound(CommandId)
    /// The strokes so far are a proper prefix of a longer chord; the
    /// dispatcher is waiting for the next stroke (or the timeout).
    case pending
    /// Nothing matched; any pending chord was discarded. The arriving stroke
    /// is consumed (it is not reprocessed as a fresh sequence).
    case unbound
    /// A pending chord expired. Carries the fallback command fired on expiry,
    /// if the exact strokes were also bound (`nil` if not).
    case timedOut(CommandId?)
    /// `poll` found nothing pending to resolve.
    case idle
}

/// The keystroke state machine: chords, pending state and timeouts.
public struct Dispatcher: Sendable {
    private let keymap: Keymap
    private let timeoutDuration: Duration
    private var pendingStrokes: [Keystroke] = []
    private var fallback: CommandId?
    private var deadlineInstant: Instant?
    private var deferredOutcome: DispatchOutcome?
    private var queuedStroke: Keystroke?

    /// A dispatcher with `DEFAULT_CHORD_TIMEOUT`.
    public init(_ keymap: Keymap) {
        self.init(keymap, timeout: DEFAULT_CHORD_TIMEOUT)
    }

    /// A dispatcher with a custom chord timeout.
    public init(_ keymap: Keymap, timeout: Duration) {
        self.keymap = keymap
        self.timeoutDuration = timeout
    }

    /// A dispatcher with a custom chord timeout.
    public static func withTimeout(_ keymap: Keymap, _ timeout: Duration) -> Dispatcher {
        Dispatcher(keymap, timeout: timeout)
    }

    /// The chord timeout.
    public var timeout: Duration { timeoutDuration }

    /// The in-progress chord strokes (empty when idle).
    public var pending: [Keystroke] { pendingStrokes }

    /// Whether a chord is in progress.
    public var isPending: Bool { !pendingStrokes.isEmpty }

    /// When the pending chord expires, if one is in progress.
    public var deadline: Instant? { deadlineInstant }

    /// Discards any pending chord and deferred outcome (e.g. on focus change).
    /// Queued strokes are dropped too.
    public mutating func reset() {
        clearPending()
        deferredOutcome = nil
        queuedStroke = nil
    }

    private mutating func clearPending() {
        pendingStrokes.removeAll()
        fallback = nil
        deadlineInstant = nil
    }

    private mutating func expire() -> CommandId? {
        let fired = fallback
        fallback = nil
        clearPending()
        return fired
    }

    /// Feeds a keystroke using the real clock.
    public mutating func dispatch(_ stroke: Keystroke, context ctx: Context) -> DispatchOutcome {
        dispatch(stroke, context: ctx, at: ContinuousClock.now)
    }

    /// Feeds a keystroke as of `now`.
    public mutating func dispatch(
        _ stroke: Keystroke,
        context ctx: Context,
        at now: Instant
    ) -> DispatchOutcome {
        if let outcome = deferredOutcome {
            deferredOutcome = nil
            // An earlier stroke's outcome was deferred behind an expiry
            // fallback; deliver it now and queue this stroke behind it.
            queuedStroke = stroke
            return outcome
        }
        if let queued = queuedStroke {
            queuedStroke = stroke
            return process(queued, ctx, now)
        }
        if isPending, let deadline = deadlineInstant, now >= deadline {
            let fired = expire()
            let outcome = process(stroke, ctx, now)
            if let command = fired {
                if outcome == .unbound {
                    return .bound(command)
                }
                deferredOutcome = outcome
                return .bound(command)
            }
            return outcome
        }
        return process(stroke, ctx, now)
    }

    /// Checks for chord expiry using the real clock.
    public mutating func poll(context ctx: Context) -> DispatchOutcome {
        poll(context: ctx, at: ContinuousClock.now)
    }

    /// Checks for chord expiry as of `now`, returning `.timedOut` (with the
    /// fallback command, if the expired strokes were also exactly bound), a
    /// deferred outcome if one is queued, or `.idle`.
    public mutating func poll(context ctx: Context, at now: Instant) -> DispatchOutcome {
        if let outcome = deferredOutcome {
            deferredOutcome = nil
            return outcome
        }
        if let queued = queuedStroke {
            queuedStroke = nil
            return process(queued, ctx, now)
        }
        if isPending, let deadline = deadlineInstant, now >= deadline {
            return .timedOut(expire())
        }
        return .idle
    }

    private mutating func process(
        _ stroke: Keystroke,
        _ ctx: Context,
        _ now: Instant
    ) -> DispatchOutcome {
        var strokes = pendingStrokes
        strokes.append(stroke)
        let candidate: KeySequence
        do {
            candidate = try KeySequence(strokes)
        } catch {
            clearPending()
            return .unbound
        }
        let exact = keymap.resolve(candidate, context: ctx)?.command
        let longer = keymap.hasLongerMatching(candidate, context: ctx)
        if longer {
            pendingStrokes = candidate.strokes
            fallback = exact
            deadlineInstant = now.advanced(by: timeoutDuration)
            return .pending
        }
        clearPending()
        if let exact {
            return .bound(exact)
        }
        return .unbound
    }
}
