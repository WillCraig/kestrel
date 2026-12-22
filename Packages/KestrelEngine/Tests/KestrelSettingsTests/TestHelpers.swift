import XCTest
import KestrelSettings
import KestrelTestSupport

// Shared helpers for the ported settings tests.

func sliceUTF8(_ input: String, start: Int, end: Int) -> String {
    let bytes = Array(input.utf8)
    return String(decoding: bytes[start..<end], as: UTF8.self)
}

func sliceUTF8(_ input: String, span: Span) -> String {
    sliceUTF8(input, start: span.startOffset, end: span.endOffset)
}

func sliceUTF8From(_ input: String, offset: Int) -> String {
    let bytes = Array(input.utf8)
    return String(decoding: bytes[offset...], as: UTF8.self)
}

func expectingJsoncError<T>(
    _ body: () throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) -> JsoncError {
    do {
        _ = try body()
        XCTFail("expected JsoncError, but call succeeded", file: file, line: line)
    } catch let error as JsoncError {
        return error
    } catch {
        XCTFail("expected JsoncError, got \(error)", file: file, line: line)
    }
    return JsoncError(message: "", span: .unknown)
}

func expectingSettingsError<T>(
    _ body: () throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) -> SettingsError {
    do {
        _ = try body()
        XCTFail("expected SettingsError, but call succeeded", file: file, line: line)
    } catch let error as SettingsError {
        return error
    } catch {
        XCTFail("expected SettingsError, got \(error)", file: file, line: line)
    }
    return SettingsError(kind: .parse, layer: "", path: "", span: nil, message: "")
}

func randomScalar(_ rng: inout SplitMix64) -> Unicode.Scalar {
    while true {
        let raw = UInt32(truncatingIfNeeded: rng.next()) % 0x110000
        if raw >= 0xD800 && raw <= 0xDFFF { continue }
        if let scalar = Unicode.Scalar(raw) { return scalar }
    }
}

func randomText(_ rng: inout SplitMix64, maxLength: Int) -> String {
    let length = Int(rng.next() % UInt64(maxLength + 1))
    var out = String()
    for _ in 0..<length {
        out.unicodeScalars.append(randomScalar(&rng))
    }
    return out
}

func randomU32Range(_ rng: inout SplitMix64, _ range: ClosedRange<UInt32>) -> UInt32 {
    let span = UInt64(range.upperBound - range.lowerBound) + 1
    return range.lowerBound + UInt32(rng.next() % span)
}

func tempDirectory(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
