// Generates unicode_tables.blood from the Swift standard library's Unicode
// scalar properties so the Blood engine matches KestrelRegex's semantics.
//
// Run: swift tools/gen_unicode.swift > unicode_tables.blood

import Foundation

let maxScalar = 0x110000

let categoryNames: [(Unicode.GeneralCategory, String)] = [
    (.uppercaseLetter, "UppercaseLetter"),
    (.lowercaseLetter, "LowercaseLetter"),
    (.titlecaseLetter, "TitlecaseLetter"),
    (.modifierLetter, "ModifierLetter"),
    (.otherLetter, "OtherLetter"),
    (.nonspacingMark, "NonspacingMark"),
    (.spacingMark, "SpacingMark"),
    (.enclosingMark, "EnclosingMark"),
    (.decimalNumber, "DecimalNumber"),
    (.letterNumber, "LetterNumber"),
    (.otherNumber, "OtherNumber"),
    (.connectorPunctuation, "ConnectorPunctuation"),
    (.dashPunctuation, "DashPunctuation"),
    (.openPunctuation, "OpenPunctuation"),
    (.closePunctuation, "ClosePunctuation"),
    (.initialPunctuation, "InitialPunctuation"),
    (.finalPunctuation, "FinalPunctuation"),
    (.otherPunctuation, "OtherPunctuation"),
    (.mathSymbol, "MathSymbol"),
    (.currencySymbol, "CurrencySymbol"),
    (.modifierSymbol, "ModifierSymbol"),
    (.otherSymbol, "OtherSymbol"),
    (.spaceSeparator, "SpaceSeparator"),
    (.lineSeparator, "LineSeparator"),
    (.paragraphSeparator, "ParagraphSeparator"),
    (.control, "Control"),
    (.format, "Format"),
    (.surrogate, "Surrogate"),
    (.privateUse, "PrivateUse"),
    (.unassigned, "Unassigned"),
]

func categoryIndex(_ c: Unicode.GeneralCategory) -> Int {
    for (i, pair) in categoryNames.enumerated() where pair.0 == c { return i }
    return categoryNames.count - 1
}

func csv(_ values: [UInt32]) -> String {
    var out = ""
    for (i, v) in values.enumerated() {
        if i > 0 { out += ", " }
        if i % 16 == 0 { out += "\n    " }
        out += String(v)
    }
    out += "\n"
    return out
}

func rangeTable(name: String) -> (starts: [UInt32], ends: [UInt32], ids: [UInt32]) {
    var starts: [UInt32] = []
    var ends: [UInt32] = []
    var ids: [UInt32] = []
    var currentStart: UInt32 = 0
    var currentId: UInt32 = 0
    var have = false
    for v in 0..<maxScalar {
        let id: UInt32
        if let scalar = Unicode.Scalar(v) {
            id = UInt32(categoryIndex(scalar.properties.generalCategory))
        } else {
            id = UInt32(categoryIndex(.surrogate))
        }
        if have && id == currentId {
            continue
        }
        if have {
            starts.append(currentStart)
            ends.append(UInt32(v - 1))
            ids.append(currentId)
        }
        currentStart = UInt32(v)
        currentId = id
        have = true
    }
    if have {
        starts.append(currentStart)
        ends.append(UInt32(maxScalar - 1))
        ids.append(currentId)
    }
    return (starts, ends, ids)
}

func boolRanges(_ pred: (Unicode.Scalar) -> Bool) -> [UInt32] {
    // Flat [start, end] pairs.
    var out: [UInt32] = []
    var start: UInt32 = 0
    var inRange = false
    for v in 0..<maxScalar {
        let match: Bool
        if let scalar = Unicode.Scalar(v) {
            match = pred(scalar)
        } else {
            match = false
        }
        if match && !inRange {
            start = UInt32(v)
            inRange = true
        } else if !match && inRange {
            out.append(start)
            out.append(UInt32(v - 1))
            inRange = false
        }
    }
    if inRange {
        out.append(start)
        out.append(UInt32(maxScalar - 1))
    }
    return out
}

func swiftWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    if v < 128 { return v == 0x20 || (v >= 0x09 && v <= 0x0D) }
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

func mapping(_ name: String, _ value: (Unicode.Scalar) -> Unicode.Scalar?) -> ([UInt32], [UInt32]) {
    var from: [UInt32] = []
    var to: [UInt32] = []
    for v in 128..<maxScalar {
        guard let scalar = Unicode.Scalar(v) else { continue }
        if let mapped = value(scalar), mapped != scalar {
            from.append(UInt32(v))
            to.append(UInt32(mapped.value))
        }
    }
    return (from, to)
}

func singleLower(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
    let mapping = scalar.properties.lowercaseMapping
    if mapping.unicodeScalars.count == 1 { return mapping.unicodeScalars.first }
    return nil
}

func singleUpper(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
    let mapping = scalar.properties.uppercaseMapping
    if mapping.unicodeScalars.count == 1 { return mapping.unicodeScalars.first }
    return nil
}

func fold(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
    if let upper = singleUpper(scalar), let lower = singleLower(upper) {
        return lower == scalar ? nil : lower
    }
    if let lower = singleLower(scalar) {
        return lower == scalar ? nil : lower
    }
    return nil
}

let cats = rangeTable(name: "cat")
let alpha = boolRanges { $0.properties.isAlphabetic }
let space = boolRanges { swiftWhitespace($0) }
let lowers = mapping("lower") { singleLower($0) }
let uppers = mapping("upper") { singleUpper($0) }
let folds = mapping("fold") { fold($0) }

print("// Generated by tools/gen_unicode.swift from the Swift standard library. Do not edit.")
print("namespace kestrel.regex")
print("")
print("@derive(Copy, Eq)\npub enum GenCat {")
for (_, name) in categoryNames {
    print("    \(name)")
}
print("}")
print("")
print("const CAT_COUNT: u64 = \(cats.starts.count)")
print("const CAT_STARTS: [u32; \(cats.starts.count)] = [\(csv(cats.starts))]")
print("const CAT_ENDS: [u32; \(cats.ends.count)] = [\(csv(cats.ends))]")
print("const CAT_IDS: [u32; \(cats.ids.count)] = [\(csv(cats.ids))]")
print("")
print("const ALPHA_COUNT: u64 = \(alpha.count / 2)")
print("const ALPHA_RANGES: [u32; \(alpha.count)] = [\(csv(alpha))]")
print("")
print("const SPACE_COUNT: u64 = \(space.count / 2)")
print("const SPACE_RANGES: [u32; \(space.count)] = [\(csv(space))]")
print("")
print("const LOWER_COUNT: u64 = \(lowers.0.count)")
print("const LOWER_FROM: [u32; \(lowers.0.count)] = [\(csv(lowers.0))]")
print("const LOWER_TO: [u32; \(lowers.1.count)] = [\(csv(lowers.1))]")
print("")
print("const UPPER_COUNT: u64 = \(uppers.0.count)")
print("const UPPER_FROM: [u32; \(uppers.0.count)] = [\(csv(uppers.0))]")
print("const UPPER_TO: [u32; \(uppers.1.count)] = [\(csv(uppers.1))]")
print("")
print("const FOLD_COUNT: u64 = \(folds.0.count)")
print("const FOLD_FROM: [u32; \(folds.0.count)] = [\(csv(folds.0))]")
print("const FOLD_TO: [u32; \(folds.1.count)] = [\(csv(folds.1))]")
