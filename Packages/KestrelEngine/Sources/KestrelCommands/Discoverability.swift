// Port of `core/crates/commands/src/discoverability.rs`.
//
// Cmd-hold discoverability data: the export the shell renders while the user
// holds Cmd, showing every command's current keybinding.

import Foundation

/// One row of the Cmd-hold discoverability overlay: a command, the keys
/// currently bound to it, and the context it applies in.
public struct DiscoverabilityEntry: Equatable, Hashable, Sendable {
    /// The bound command's id.
    public let command: CommandId
    /// The command's palette title.
    public let title: String
    /// The command's palette category (the overlay's group heading).
    public let category: Category
    /// Mac-style display form of the bound sequence, e.g. `⌘⇧P` or `⌘K ⌘S`.
    public let keys: String
    /// The bound key sequence itself.
    public let sequence: KeySequence
    /// Context predicate the binding applies under, in `Predicate` display
    /// form. `nil` means the binding is unconditional.
    public let when: String?
    /// Which layer the binding came from.
    public let layer: Layer

    public init(
        command: CommandId,
        title: String,
        category: Category,
        keys: String,
        sequence: KeySequence,
        when: String?,
        layer: Layer
    ) {
        self.command = command
        self.title = title
        self.category = category
        self.keys = keys
        self.sequence = sequence
        self.when = when
        self.layer = layer
    }
}

private struct DiscoverabilityKey: Hashable {
    let command: CommandId
    let sequence: KeySequence
    let when: String
}

/// Exports the discoverability overlay data for `keymap` against `registry`:
/// one entry per effective binding of a registered command, sorted by
/// category, then title, then keys, then command id. Bindings naming
/// unregistered commands are skipped, and exact duplicates across layers
/// collapse to the higher-layer entry.
public func discoverabilityEntries(
    _ keymap: Keymap,
    _ registry: CommandRegistry
) -> [DiscoverabilityEntry] {
    // (command, sequence, when) -> winning binding. The `when` string is the
    // dedupe key: the same keys bound to the same command under different
    // contexts are distinct overlay rows.
    var winning: [DiscoverabilityKey: Binding] = [:]
    for binding in keymap.bindings() {
        if registry.get(binding.command) == nil {
            continue
        }
        let key = DiscoverabilityKey(
            command: binding.command,
            sequence: binding.sequence,
            when: binding.predicate.description
        )
        if let existing = winning[key], existing.layer >= binding.layer {
            continue
        }
        winning[key] = binding
    }
    var entries: [DiscoverabilityEntry] = winning.values.map { binding in
        let command = registry.get(binding.command)!
        return DiscoverabilityEntry(
            command: command.id,
            title: command.title,
            category: command.category,
            keys: displaySequence(binding.sequence),
            sequence: binding.sequence,
            when: binding.predicate.isAlways ? nil : binding.predicate.description,
            layer: binding.layer
        )
    }
    entries.sort { a, b in
        if a.category != b.category { return a.category < b.category }
        if a.title != b.title { return a.title < b.title }
        if a.keys != b.keys { return a.keys < b.keys }
        if a.command != b.command { return a.command < b.command }
        if a.when != b.when { return optionalStringLess(a.when, b.when) }
        return false
    }
    return entries
}

private func optionalStringLess(_ a: String?, _ b: String?) -> Bool {
    switch (a, b) {
    case (nil, nil):
        return false
    case (nil, _):
        return true
    case (_, nil):
        return false
    case let (x?, y?):
        return x < y
    }
}

/// Formats a key sequence the way a Mac keyboard shows it: modifiers as `⌘`
/// (cmd), `⌃` (ctrl), `⌥` (alt), `⇧` (shift) in that order immediately before
/// the key, chords separated by a space. Named keys become their glyphs (`↓`,
/// `⎋`, `↩`, …) or a capitalised name (`Space`, `Home`, `F5`); a single
/// character is uppercased.
public func displaySequence(_ sequence: KeySequence) -> String {
    var parts: [String] = []
    parts.reserveCapacity(sequence.count)
    for stroke in sequence.strokes {
        parts.append(displayStroke(stroke))
    }
    return parts.joined(separator: " ")
}

private func displayStroke(_ stroke: Keystroke) -> String {
    var out = ""
    // Same order as Keystroke's description: cmd, ctrl, alt, shift.
    if stroke.modifiers.cmd { out += "⌘" }
    if stroke.modifiers.ctrl { out += "⌃" }
    if stroke.modifiers.alt { out += "⌥" }
    if stroke.modifiers.shift { out += "⇧" }
    out += displayKey(stroke.key)
    return out
}

private func displayKey(_ key: String) -> String {
    switch key {
    case "arrowup": return "↑"
    case "arrowdown": return "↓"
    case "arrowleft": return "←"
    case "arrowright": return "→"
    case "escape": return "⎋"
    case "enter": return "↩"
    case "tab": return "⇥"
    case "backspace": return "⌫"
    case "delete": return "⌦"
    case "space": return "Space"
    case "home": return "Home"
    case "end": return "End"
    case "pageup": return "PgUp"
    case "pagedown": return "PgDn"
    default: break
    }
    let scalars = Array(key.unicodeScalars)
    guard let first = scalars.first else { return "" }
    if scalars.count == 1 {
        return String(first).uppercased()
    }
    let rest = String(String.UnicodeScalarView(scalars.dropFirst()))
    return String(first).uppercased() + rest
}
