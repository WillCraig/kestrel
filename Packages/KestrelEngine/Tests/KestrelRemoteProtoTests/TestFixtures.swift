// Shared fixture locator for KestrelRemoteProtoTests.
// The test target has no bundle resource declaration, so fixtures are located
// relative to this source file (kept byte-identical to the Rust originals).
import Foundation
@testable import KestrelRemoteProto

enum TestFixtures {
    static let directory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    static func string(_ name: String) throws -> String {
        try String(contentsOf: url(name), encoding: .utf8)
    }

    static func trimEnd(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        return result
    }
}
