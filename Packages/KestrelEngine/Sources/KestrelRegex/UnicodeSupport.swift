// Unicode scalar predicates, property classes, simple case folding and
// character-class matching for KestrelRegex.

enum ScriptID: Sendable {
    case latin
    case greek
    case cyrillic
    case arabic
    case hebrew
    case han
    case hiragana
    case katakana
    case hangul
    case devanagari
    case thai
}

/// A predicate over Unicode scalars used by `\d \w \s`, `\p{...}` and
/// character classes.
enum PropertyPredicate: Sendable {
    case category(Unicode.GeneralCategory)
    case majorCategory(UInt8)
    case script(ScriptID)
    case word
    case digit
    case whitespace
    case alphabetic
    case ascii
    case any
    case assigned

    func rawMatches(_ scalar: Unicode.Scalar) -> Bool {
        switch self {
        case .category(let category):
            return scalar.properties.generalCategory == category
        case .majorCategory(let major):
            return majorCategoryOf(scalar) == major
        case .script(let script):
            return scriptMatches(script, value: scalar.value)
        case .word:
            return isWordScalar(scalar)
        case .digit:
            return isDigitScalar(scalar)
        case .whitespace:
            return isWhitespaceScalar(scalar)
        case .alphabetic:
            return scalar.properties.isAlphabetic
        case .ascii:
            return scalar.value <= 0x7F
        case .any:
            return true
        case .assigned:
            return scalar.properties.generalCategory != .unassigned
        }
    }
}

enum ClassAtom: Sendable {
    case range(UInt32, UInt32)
    case predicate(PropertyPredicate, negated: Bool)
}

/// A compiled character class (`[...]`, `\d`, `\p{...}`). Matching is
/// O(atoms); the class is a value type stored inside the program.
struct CharClass: Sendable {
    let negated: Bool
    let caseInsensitive: Bool
    let atoms: [ClassAtom]

    func matchesPositive(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        for atom in atoms {
            switch atom {
            case .range(let lo, let hi):
                if value >= lo && value <= hi { return true }
            case .predicate(let predicate, let negated):
                let matched = predicate.rawMatches(scalar)
                if negated ? !matched : matched { return true }
            }
        }
        return false
    }

    func matches(_ scalar: Unicode.Scalar) -> Bool {
        var positive = matchesPositive(scalar)
        if !positive && caseInsensitive {
            let folded = foldScalar(scalar)
            if folded != scalar && matchesPositive(folded) {
                positive = true
            } else if let lower = singleLowercase(scalar), lower != scalar, lower != folded,
                      matchesPositive(lower) {
                positive = true
            } else if let upper = singleUppercase(scalar), upper != scalar, upper != folded,
                      matchesPositive(upper) {
                positive = true
            }
        }
        return negated ? !positive : positive
    }
}

// MARK: - Scalar predicates

@inline(__always)
func asciiLowerValue(_ value: UInt32) -> UInt32 {
    (value >= 0x41 && value <= 0x5A) ? value + 0x20 : value
}

@inline(__always)
func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value >= 0x30 && scalar.value <= 0x39
}

@inline(__always)
func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
}

@inline(__always)
func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    isASCIIAlpha(scalar) || isASCIIDigit(scalar)
}

@inline(__always)
func isHexDigit(_ scalar: Unicode.Scalar) -> UInt32? {
    let v = scalar.value
    if v >= 0x30 && v <= 0x39 { return v - 0x30 }
    if v >= 0x41 && v <= 0x46 { return v - 0x41 + 10 }
    if v >= 0x61 && v <= 0x66 { return v - 0x61 + 10 }
    return nil
}

@inline(__always)
func isDigitScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    if v < 128 { return v >= 0x30 && v <= 0x39 }
    return scalar.properties.generalCategory == .decimalNumber
}

func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    if v < 128 {
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }
    let properties = scalar.properties
    if properties.isAlphabetic { return true }
    switch properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .connectorPunctuation:
        return true
    default:
        return v == 0x200C || v == 0x200D
    }
}

@inline(__always)
func isWhitespaceScalar(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    if v < 128 {
        return v == 0x20 || (v >= 0x09 && v <= 0x0D)
    }
    if scalar.properties.isWhitespace { return true }
    switch v {
    case 0x0085, 0x00A0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
        return true
    case 0x2000...0x200A:
        return true
    default:
        return false
    }
}

// MARK: - Case folding (Unicode simple, one-to-one)

func foldScalar(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
    let v = scalar.value
    if v < 128 {
        let lower = asciiLowerValue(v)
        return lower == v ? scalar : (Unicode.Scalar(lower) ?? scalar)
    }
    // Prefer uppercasing then lowercasing so Greek final sigma (ς),
    // sigma (σ) and capital sigma (Σ) share the canonical fold 'σ'.
    let upper = scalar.properties.uppercaseMapping
    if upper.unicodeScalars.count == 1, let u = upper.unicodeScalars.first {
        let lower = u.properties.lowercaseMapping
        if lower.unicodeScalars.count == 1, let l = lower.unicodeScalars.first {
            return l
        }
    }
    let lower = scalar.properties.lowercaseMapping
    if lower.unicodeScalars.count == 1, let l = lower.unicodeScalars.first {
        return l
    }
    return scalar
}

func singleLowercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
    let v = scalar.value
    if v < 128 {
        let lower = asciiLowerValue(v)
        return Unicode.Scalar(lower)
    }
    let mapping = scalar.properties.lowercaseMapping
    if mapping.unicodeScalars.count == 1 {
        return mapping.unicodeScalars.first
    }
    return nil
}

func singleUppercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
    let v = scalar.value
    if v < 128 {
        if v >= 0x61 && v <= 0x7A {
            return Unicode.Scalar(v - 0x20)
        }
        return scalar
    }
    let mapping = scalar.properties.uppercaseMapping
    if mapping.unicodeScalars.count == 1 {
        return mapping.unicodeScalars.first
    }
    return nil
}

@inline(__always)
func literalMatches(_ scalar: Unicode.Scalar, target: Unicode.Scalar, caseInsensitive: Bool) -> Bool {
    if scalar == target { return true }
    guard caseInsensitive else { return false }
    if scalar.value < 128 && target.value < 128 {
        return asciiLowerValue(scalar.value) == asciiLowerValue(target.value)
    }
    return foldScalar(scalar) == foldScalar(target)
}

// MARK: - General categories

func majorCategoryOf(_ scalar: Unicode.Scalar) -> UInt8 {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
        return 0x4C // L
    case .nonspacingMark, .spacingMark, .enclosingMark:
        return 0x4D // M
    case .decimalNumber, .letterNumber, .otherNumber:
        return 0x4E // N
    case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
         .initialPunctuation, .finalPunctuation, .otherPunctuation:
        return 0x50 // P
    case .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
        return 0x53 // S
    case .spaceSeparator, .lineSeparator, .paragraphSeparator:
        return 0x5A // Z
    case .control, .format, .surrogate, .privateUse, .unassigned:
        return 0x43 // C
    @unknown default:
        return 0x43
    }
}

func categoryPredicate(_ normalized: String) -> PropertyPredicate? {
    switch normalized {
    case "l", "letter":
        return .majorCategory(0x4C)
    case "lu", "uppercaseletter":
        return .category(.uppercaseLetter)
    case "ll", "lowercaseletter":
        return .category(.lowercaseLetter)
    case "lt", "titlecaseletter":
        return .category(.titlecaseLetter)
    case "lm", "modifierletter":
        return .category(.modifierLetter)
    case "lo", "otherletter":
        return .category(.otherLetter)
    case "m", "mark", "combiningmark":
        return .majorCategory(0x4D)
    case "mn", "nonspacingmark":
        return .category(.nonspacingMark)
    case "mc", "spacingmark":
        return .category(.spacingMark)
    case "me", "enclosingmark":
        return .category(.enclosingMark)
    case "n", "number":
        return .majorCategory(0x4E)
    case "nd", "decimalnumber":
        return .category(.decimalNumber)
    case "nl", "letternumber":
        return .category(.letterNumber)
    case "no", "othernumber":
        return .category(.otherNumber)
    case "p", "punctuation":
        return .majorCategory(0x50)
    case "pc", "connectorpunctuation":
        return .category(.connectorPunctuation)
    case "pd", "dashpunctuation":
        return .category(.dashPunctuation)
    case "ps", "openpunctuation":
        return .category(.openPunctuation)
    case "pe", "closepunctuation":
        return .category(.closePunctuation)
    case "pi", "initialpunctuation":
        return .category(.initialPunctuation)
    case "pf", "finalpunctuation":
        return .category(.finalPunctuation)
    case "po", "otherpunctuation":
        return .category(.otherPunctuation)
    case "s", "symbol":
        return .majorCategory(0x53)
    case "sm", "mathsymbol":
        return .category(.mathSymbol)
    case "sc", "currencysymbol":
        return .category(.currencySymbol)
    case "sk", "modifiersymbol":
        return .category(.modifierSymbol)
    case "so", "othersymbol":
        return .category(.otherSymbol)
    case "z", "separator":
        return .majorCategory(0x5A)
    case "zs", "spaceseparator":
        return .category(.spaceSeparator)
    case "zl", "lineseparator":
        return .category(.lineSeparator)
    case "zp", "paragraphseparator":
        return .category(.paragraphSeparator)
    case "c", "other":
        return .majorCategory(0x43)
    case "cc", "control":
        return .category(.control)
    case "cf", "format":
        return .category(.format)
    case "cs", "surrogate":
        return .category(.surrogate)
    case "co", "privateuse":
        return .category(.privateUse)
    case "cn", "unassigned":
        return .category(.unassigned)
    default:
        return nil
    }
}

func scriptID(_ normalized: String) -> ScriptID? {
    switch normalized {
    case "latin", "latn": return .latin
    case "greek", "grek": return .greek
    case "cyrillic", "cyrl": return .cyrillic
    case "arabic", "arab": return .arabic
    case "hebrew", "hebr": return .hebrew
    case "han", "hani": return .han
    case "hiragana", "hira": return .hiragana
    case "katakana", "kana": return .katakana
    case "hangul", "hang": return .hangul
    case "devanagari", "deva": return .devanagari
    case "thai": return .thai
    default: return nil
    }
}

func binaryPredicate(_ normalized: String) -> PropertyPredicate? {
    switch normalized {
    case "alphabetic", "alpha": return .alphabetic
    case "whitespace", "whitespaceproperty", "wspace": return .whitespace
    case "ascii": return .ascii
    case "any": return .any
    case "assigned": return .assigned
    default: return nil
    }
}

// MARK: - Script ranges

private let latinRanges: [(UInt32, UInt32)] = [
    (0x0041, 0x005A), (0x0061, 0x007A), (0x00AA, 0x00AA), (0x00BA, 0x00BA),
    (0x00C0, 0x00D6), (0x00D8, 0x00F6), (0x00F8, 0x02B8), (0x02E0, 0x02E4),
    (0x1D00, 0x1D25), (0x1D2C, 0x1D5C), (0x1D62, 0x1D65), (0x1D6B, 0x1D77),
    (0x1D79, 0x1DBE), (0x1E00, 0x1EFF), (0x2071, 0x2071), (0x207F, 0x207F),
    (0x2090, 0x209C), (0x212A, 0x212B), (0x2132, 0x2132), (0x214E, 0x214E),
    (0x2160, 0x2188), (0x2C60, 0x2C7F), (0xA722, 0xA787), (0xA78B, 0xA7CA),
    (0xA7D0, 0xA7D9), (0xA7F2, 0xA7FF), (0xAB30, 0xAB5A), (0xAB5C, 0xAB64),
    (0xFB00, 0xFB06), (0xFF21, 0xFF3A), (0xFF41, 0xFF5A),
]

private let greekRanges: [(UInt32, UInt32)] = [
    (0x0370, 0x0373), (0x0376, 0x0377), (0x037A, 0x037D), (0x037F, 0x037F),
    (0x0386, 0x0386), (0x0388, 0x038A), (0x038C, 0x038C), (0x038E, 0x03A1),
    (0x03A3, 0x03E1), (0x03F0, 0x03FF), (0x1D26, 0x1D2A), (0x1D5D, 0x1D61),
    (0x1D66, 0x1D6A), (0x1DBF, 0x1DBF), (0x1F00, 0x1F15), (0x1F18, 0x1F1D),
    (0x1F20, 0x1F45), (0x1F48, 0x1F4D), (0x1F50, 0x1F57), (0x1F59, 0x1F59),
    (0x1F5B, 0x1F5B), (0x1F5D, 0x1F5D), (0x1F5F, 0x1F7D), (0x1F80, 0x1FB4),
    (0x1FB6, 0x1FC4), (0x1FC6, 0x1FD3), (0x1FD6, 0x1FDB), (0x1FDD, 0x1FEF),
    (0x1FF2, 0x1FF4), (0x1FF6, 0x1FFE), (0x2126, 0x2126), (0xAB65, 0xAB65),
]

private let cyrillicRanges: [(UInt32, UInt32)] = [
    (0x0400, 0x0484), (0x0487, 0x052F), (0x1C80, 0x1C88), (0x1D2B, 0x1D2B),
    (0x1D78, 0x1D78), (0x2DE0, 0x2DFF), (0xA640, 0xA69F), (0xFE2E, 0xFE2F),
]

private let arabicRanges: [(UInt32, UInt32)] = [
    (0x0600, 0x0604), (0x0606, 0x060B), (0x060D, 0x061A), (0x061C, 0x061E),
    (0x0620, 0x063F), (0x0641, 0x064A), (0x0656, 0x066F), (0x0671, 0x06DC),
    (0x06DE, 0x06FF), (0x0750, 0x077F), (0x0870, 0x08FF), (0xFB50, 0xFBC2),
    (0xFBD3, 0xFD3D), (0xFD40, 0xFD8F), (0xFD92, 0xFDC7), (0xFDCF, 0xFDCF),
    (0xFDF0, 0xFDFF), (0xFE70, 0xFE74), (0xFE76, 0xFEFC),
]

private let hebrewRanges: [(UInt32, UInt32)] = [
    (0x0591, 0x05C7), (0x05D0, 0x05EA), (0x05EF, 0x05F4),
    (0xFB1D, 0xFB36), (0xFB38, 0xFB3C), (0xFB3E, 0xFB3E),
    (0xFB40, 0xFB41), (0xFB43, 0xFB44), (0xFB46, 0xFB4F),
]

private let hanRanges: [(UInt32, UInt32)] = [
    (0x2E80, 0x2E99), (0x2E9B, 0x2EF3), (0x2F00, 0x2FD5), (0x3005, 0x3005),
    (0x3007, 0x3007), (0x3021, 0x3029), (0x3038, 0x303B), (0x3400, 0x4DBF),
    (0x4E00, 0x9FFF), (0xF900, 0xFA6D), (0xFA70, 0xFAD9),
    (0x16FE2, 0x16FE3), (0x20000, 0x2A6DF), (0x2A700, 0x2B73F),
    (0x2B740, 0x2B81F), (0x2B820, 0x2CEAF), (0x2CEB0, 0x2EBEF),
    (0x2F800, 0x2FA1F), (0x30000, 0x3134F),
]

private let hiraganaRanges: [(UInt32, UInt32)] = [
    (0x3041, 0x3096), (0x309D, 0x309F), (0x1B001, 0x1B11F),
    (0x1B150, 0x1B152), (0x1F200, 0x1F200),
]

private let katakanaRanges: [(UInt32, UInt32)] = [
    (0x30A1, 0x30FA), (0x30FD, 0x30FF), (0x31F0, 0x31FF),
    (0x32D0, 0x32FE), (0x3300, 0x3357), (0xFF66, 0xFF6F),
    (0xFF71, 0xFF9D), (0x1B000, 0x1B000), (0x1B120, 0x1B122),
]

private let hangulRanges: [(UInt32, UInt32)] = [
    (0x1100, 0x11FF), (0x302E, 0x302F), (0x3131, 0x318E),
    (0x3200, 0x321E), (0x3260, 0x327E), (0xA960, 0xA97C),
    (0xAC00, 0xD7A3), (0xD7B0, 0xD7C6), (0xD7CB, 0xD7FB),
    (0xFFA0, 0xFFDC),
]

private let devanagariRanges: [(UInt32, UInt32)] = [
    (0x0900, 0x0950), (0x0955, 0x0963), (0x0966, 0x097F),
    (0xA8E0, 0xA8FF),
]

private let thaiRanges: [(UInt32, UInt32)] = [
    (0x0E01, 0x0E3A), (0x0E40, 0x0E5B),
]

func scriptMatches(_ script: ScriptID, value: UInt32) -> Bool {
    let ranges: [(UInt32, UInt32)]
    switch script {
    case .latin: ranges = latinRanges
    case .greek: ranges = greekRanges
    case .cyrillic: ranges = cyrillicRanges
    case .arabic: ranges = arabicRanges
    case .hebrew: ranges = hebrewRanges
    case .han: ranges = hanRanges
    case .hiragana: ranges = hiraganaRanges
    case .katakana: ranges = katakanaRanges
    case .hangul: ranges = hangulRanges
    case .devanagari: ranges = devanagariRanges
    case .thai: ranges = thaiRanges
    }
    for range in ranges where value >= range.0 && value <= range.1 {
        return true
    }
    return false
}

// MARK: - Property name resolution

func normalizingProperty(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
    var out = ""
    for scalar in scalars {
        let v = scalar.value
        if v == 0x5F || v == 0x2D || v == 0x20 { continue }
        out.unicodeScalars.append(scalar)
    }
    return out.lowercased()
}

func resolveUnicodeProperty(_ raw: String) throws -> PropertyPredicate {
    let scalars = Array(raw.unicodeScalars)
    var separator: Int?
    for (index, scalar) in scalars.enumerated() {
        if scalar.value == 0x3D || scalar.value == 0x3A {
            separator = index
            break
        }
    }
    var prefix: String?
    var valueSlice: ArraySlice<Unicode.Scalar> = scalars[...]
    if let separator {
        prefix = normalizingProperty(scalars[0..<separator])
        valueSlice = scalars[(separator + 1)...]
    }
    let normalized = normalizingProperty(valueSlice)
    if let prefix {
        switch prefix {
        case "gc", "generalcategory", "category":
            if let predicate = categoryPredicate(normalized) { return predicate }
        case "sc", "script", "scx", "scriptextensions":
            if let script = scriptID(normalized) { return .script(script) }
        default:
            break
        }
        throw RegexError.invalidPattern("unknown Unicode property '\(raw)'")
    }
    if let predicate = categoryPredicate(normalized) { return predicate }
    if let script = scriptID(normalized) { return .script(script) }
    if let predicate = binaryPredicate(normalized) { return predicate }
    throw RegexError.invalidPattern("unknown Unicode property '\(raw)'")
}
