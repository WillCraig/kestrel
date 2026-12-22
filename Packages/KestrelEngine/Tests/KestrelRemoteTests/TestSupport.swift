// Shared helpers for KestrelRemote tests: temporary directory fixture,
// deterministic random string/byte generators.
import Foundation
import XCTest
import KestrelTestSupport
@testable import KestrelRemote

final class TempRoot {
    let path: String

    init(label: String = "root") {
        let base = NSTemporaryDirectory()
        let unique = "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        path = (base as NSString).appendingPathComponent("kestrel-remote-\(label)-\(unique)")
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    func join(_ rel: String) -> String {
        (path as NSString).appendingPathComponent(rel)
    }

    @discardableResult
    func mkdir(_ rel: String) -> String {
        let full = join(rel)
        try? FileManager.default.createDirectory(
            atPath: full, withIntermediateDirectories: true)
        return full
    }

    @discardableResult
    func write(_ rel: String, _ bytes: [UInt8]) -> String {
        let full = join(rel)
        let parent = (full as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true)
        try? Data(bytes).write(to: URL(fileURLWithPath: full))
        return full
    }

    @discardableResult
    func write(_ rel: String, _ text: String) -> String {
        write(rel, Array(text.utf8))
    }

    @discardableResult
    func symlink(_ target: String, at rel: String) -> String {
        let full = join(rel)
        let parent = (full as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(atPath: full, withDestinationPath: target)
        return full
    }

    func exists(_ rel: String) -> Bool {
        FileManager.default.fileExists(atPath: join(rel))
    }

    func contents(_ rel: String) -> [UInt8] {
        (try? Data(contentsOf: URL(fileURLWithPath: join(rel)))).map { Array($0) } ?? []
    }
}

/// Generates a deterministic pseudo-random string of up to `maxLen`
/// characters using SplitMix64.
func randomString(_ rng: inout SplitMix64, maxLen: Int = 128) -> String {
    let length = rng.nextInt(upperBound: maxLen + 1)
    var scalars = String.UnicodeScalarView()
    let alphabet: [UnicodeScalar] = {
        var values: [UnicodeScalar] = []
        for c in UInt8(32)...UInt8(126) { values.append(UnicodeScalar(c)) }
        values.append(UnicodeScalar(0x2713)!)
        values.append(UnicodeScalar(0x20AC)!)
        values.append(UnicodeScalar(0x1F600)!)
        values.append(UnicodeScalar(0x00E9)!)
        return values
    }()
    for _ in 0..<length {
        scalars.append(alphabet[rng.nextInt(upperBound: alphabet.count)])
    }
    return String(scalars)
}

/// Generates deterministic pseudo-random bytes.
func randomBytes(_ rng: inout SplitMix64, maxLen: Int = 512) -> [UInt8] {
    let length = rng.nextInt(upperBound: maxLen + 1)
    var out = [UInt8]()
    out.reserveCapacity(length)
    for _ in 0..<length {
        out.append(UInt8(truncatingIfNeeded: rng.next()))
    }
    return out
}
