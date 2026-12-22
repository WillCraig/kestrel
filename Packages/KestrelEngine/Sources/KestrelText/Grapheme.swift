// Shared grapheme-cluster slicing helpers for KestrelText.
// The width/wrap/layout modules all measure over extended grapheme clusters; Swift's
// `Character` matches the Rust `unicode-segmentation` clusters used by the tests.

struct GraphemeSlice {
    let text: String
    let byteStart: Int
    let byteEnd: Int
    let scalarStart: Int
    let scalarEnd: Int

    var byteCount: Int { byteEnd - byteStart }
    var scalarCount: Int { scalarEnd - scalarStart }
}

func splitGraphemes(_ line: String) -> [GraphemeSlice] {
    var out: [GraphemeSlice] = []
    out.reserveCapacity(line.count)
    var byte = 0
    var scalar = 0
    for character in line {
        let text = String(character)
        let byteCount = text.utf8.count
        let scalarCount = text.unicodeScalars.count
        out.append(
            GraphemeSlice(
                text: text,
                byteStart: byte,
                byteEnd: byte + byteCount,
                scalarStart: scalar,
                scalarEnd: scalar + scalarCount
            )
        )
        byte += byteCount
        scalar += scalarCount
    }
    return out
}

@inline(__always)
func saturatingAdd(_ a: Int, _ b: Int) -> Int {
    let (result, overflow) = a.addingReportingOverflow(b)
    return overflow ? Int.max : result
}

@inline(__always)
func isASCIIString(_ line: String) -> Bool {
    line.utf8.allSatisfy { $0 < 0x80 }
}

@inline(__always)
func withUTF8Bytes<Result>(
    _ line: String,
    _ body: (UnsafeBufferPointer<UInt8>) -> Result
) -> Result {
    if let result = line.utf8.withContiguousStorageIfAvailable(body) {
        return result
    }
    return Array(line.utf8).withUnsafeBufferPointer(body)
}
