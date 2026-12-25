// Port of core/crates/remote-proto/tests/proptest_roundtrip.rs.
// Deterministic SplitMix64 property runs replace tear-pbt; 256 runs per
// property match the Rust test configuration.
import XCTest
import KestrelTestSupport
@testable import KestrelRemoteProto

final class PropertyRoundtripTests: XCTestCase {
    private static let textChars: [UInt8] = Array(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./ -".utf8)

    private func genText(_ rng: inout SplitMix64) -> String {
        let length = Int(rng.next() % 25)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(length)
        for _ in 0..<length {
            let index = Int(rng.next() % UInt64(Self.textChars.count))
            bytes.append(Self.textChars[index])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func genOptText(_ rng: inout SplitMix64) -> String? {
        rng.bool() ? genText(&rng) : nil
    }

    private func genAnyI32(_ rng: inout SplitMix64) -> Int32 {
        Int32(bitPattern: UInt32(truncatingIfNeeded: rng.next()))
    }

    private func genAnyI64(_ rng: inout SplitMix64) -> Int64 {
        Int64(bitPattern: rng.next())
    }

    private func genEnv(_ rng: inout SplitMix64) -> [EnvEntry] {
        let count = Int(rng.next() % 3)
        var entries: [EnvEntry] = []
        for _ in 0..<count {
            entries.append(EnvEntry(key: genText(&rng), value: genText(&rng)))
        }
        return entries
    }

    private func genCaps(_ rng: inout SplitMix64) -> Capabilities {
        Capabilities(
            exec: rng.bool(),
            pty: rng.bool(),
            lsp: rng.bool(),
            fsRead: rng.bool(),
            fsWrite: rng.bool(),
            fsWatch: rng.bool(),
            search: rng.bool(),
            fsMutate: rng.bool(),
            dap: rng.bool()
        )
    }

    private func genFsKind(_ rng: inout SplitMix64) -> FsKind {
        switch Int(rng.next() % 4) {
        case 0: return .file
        case 1: return .directory
        case 2: return .symlink
        default: return .other
        }
    }

    private func genFsEntry(_ rng: inout SplitMix64) -> FsEntry {
        FsEntry(
            name: genText(&rng),
            path: genText(&rng),
            kind: genFsKind(&rng),
            size: rng.bool() ? rng.next() : nil,
            modifiedUnixSecs: rng.bool() ? genAnyI64(&rng) : nil
        )
    }

    private func genFsStat(_ rng: inout SplitMix64) -> FsStat {
        FsStat(
            path: genText(&rng),
            kind: genFsKind(&rng),
            size: rng.bool() ? rng.next() : nil,
            modifiedUnixSecs: rng.bool() ? genAnyI64(&rng) : nil,
            readonly: rng.bool()
        )
    }

    private func genWatchEvent(_ rng: inout SplitMix64) -> WatchEvent {
        switch Int(rng.next() % 4) {
        case 0: return .created(path: genText(&rng))
        case 1: return .modified(path: genText(&rng))
        case 2: return .removed(path: genText(&rng))
        default: return .renamed(from: genText(&rng), to: genText(&rng))
        }
    }

    private func genSearchHit(_ rng: inout SplitMix64) -> SearchHit {
        let line = rng.next() % 100_000
        let column: UInt64? = rng.bool() ? rng.next() % 200 : nil
        return SearchHit(path: genText(&rng), line: line, column: column, text: genText(&rng))
    }

    private func genErrorCode(_ rng: inout SplitMix64) -> ErrorCode {
        switch Int(rng.next() % 11) {
        case 0: return .unsupportedProtocol
        case 1: return .forbidden
        case 2: return .notFound
        case 3: return .invalidInput
        case 4: return .cancelled
        case 5: return .timeout
        case 6: return .io
        case 7: return .internal
        case 8: return .notImplemented
        case 9: return .alreadyExists
        default: return .permissionDenied
        }
    }

    private func genStringVec(_ rng: inout SplitMix64, maxCount: Int) -> [String] {
        let count = Int(rng.next() % UInt64(maxCount))
        var values: [String] = []
        for _ in 0..<count {
            values.append(genText(&rng))
        }
        return values
    }

    private func genU16Size(_ rng: inout SplitMix64) -> UInt16 {
        UInt16(1 + rng.next() % 499)
    }

    private func genRequest(_ rng: inout SplitMix64) -> Request {
        switch Int(rng.next() % 23) {
        case 0:
            return .hello(
                id: rng.next(),
                protocol: 1,
                version: genText(&rng),
                capabilities: genCaps(&rng),
                authToken: genOptText(&rng)
            )
        case 1:
            return .exec(
                id: rng.next(),
                program: genText(&rng),
                args: genStringVec(&rng, maxCount: 4),
                cwd: genOptText(&rng),
                env: genEnv(&rng),
                stdin: genOptText(&rng),
                timeoutMs: rng.bool() ? rng.next() : nil
            )
        case 2:
            return .cancel(id: rng.next(), target: rng.next())
        case 3:
            return .ptyOpen(
                id: rng.next(),
                command: genOptText(&rng),
                args: genStringVec(&rng, maxCount: 3),
                cwd: genOptText(&rng),
                env: genEnv(&rng),
                cols: genU16Size(&rng),
                rows: genU16Size(&rng)
            )
        case 4:
            return .ptyInput(id: rng.next(), data: genText(&rng))
        case 5:
            return .ptyResize(
                id: rng.next(), cols: genU16Size(&rng), rows: genU16Size(&rng))
        case 6:
            return .ptyClose(id: rng.next())
        case 7:
            return .lspSpawn(
                id: rng.next(),
                program: genText(&rng),
                args: genStringVec(&rng, maxCount: 3),
                cwd: genOptText(&rng),
                env: genEnv(&rng)
            )
        case 8:
            return .lspData(id: rng.next(), data: genText(&rng))
        case 9:
            return .lspClose(id: rng.next())
        case 10:
            return .fsRead(
                id: rng.next(),
                path: genText(&rng),
                offset: rng.bool() ? rng.next() : nil,
                maxBytes: rng.bool() ? rng.next() % 1_000_000 : nil
            )
        case 11:
            return .fsWrite(
                id: rng.next(),
                path: genText(&rng),
                data: genText(&rng),
                atomic: rng.bool()
            )
        case 12:
            return .fsList(
                id: rng.next(), path: genText(&rng), includeHidden: rng.bool())
        case 13:
            return .fsStat(id: rng.next(), path: genText(&rng))
        case 14:
            return .fsWatch(
                id: rng.next(), path: genText(&rng), recursive: rng.bool())
        case 15:
            return .fsCopy(
                id: rng.next(),
                path: genText(&rng),
                to: genText(&rng),
                overwrite: rng.bool()
            )
        case 16:
            return .fsRename(
                id: rng.next(),
                path: genText(&rng),
                to: genText(&rng),
                overwrite: rng.bool()
            )
        case 17:
            return .fsCreateDir(
                id: rng.next(), path: genText(&rng), all: rng.bool())
        case 18:
            return .fsRemove(id: rng.next(), path: genText(&rng))
        case 19:
            return .dapSpawn(
                id: rng.next(),
                program: genText(&rng),
                args: genStringVec(&rng, maxCount: 3),
                cwd: genOptText(&rng),
                env: genEnv(&rng)
            )
        case 20:
            return .dapData(id: rng.next(), data: genText(&rng))
        case 21:
            return .dapClose(id: rng.next())
        default:
            return .search(
                id: rng.next(),
                root: genText(&rng),
                pattern: genText(&rng),
                regex: rng.bool(),
                caseSensitive: rng.bool(),
                glob: genOptText(&rng),
                maxResults: rng.bool() ? rng.next() % 10_000 : nil
            )
        }
    }

    private func genResponse(_ rng: inout SplitMix64) -> Response {
        switch Int(rng.next() % 17) {
        case 0:
            return .pong(
                id: rng.next(),
                protocol: 1,
                version: genText(&rng),
                capabilities: genCaps(&rng)
            )
        case 1:
            return .ack(id: rng.next())
        case 2:
            return .output(
                id: rng.next(),
                stream: rng.bool() ? .stdout : .stderr,
                data: genText(&rng)
            )
        case 3:
            return .exit(id: rng.next(), code: genAnyI32(&rng))
        case 4:
            return .error(
                id: rng.next(),
                code: genErrorCode(&rng),
                message: genText(&rng)
            )
        case 5:
            return .ptyOpened(id: rng.next())
        case 6:
            return .ptyOutput(id: rng.next(), data: genText(&rng))
        case 7:
            return .lspSpawned(id: rng.next())
        case 8:
            return .lspData(id: rng.next(), data: genText(&rng))
        case 9:
            return .fsReadResult(
                id: rng.next(),
                path: genText(&rng),
                data: genText(&rng),
                eof: rng.bool()
            )
        case 10:
            let count = Int(rng.next() % 4)
            var entries: [FsEntry] = []
            for _ in 0..<count {
                entries.append(genFsEntry(&rng))
            }
            return .fsListResult(id: rng.next(), path: genText(&rng), entries: entries)
        case 11:
            return .fsStatResult(id: rng.next(), stat: genFsStat(&rng))
        case 12:
            return .fsWatchEvent(id: rng.next(), event: genWatchEvent(&rng))
        case 14:
            return .dapSpawned(id: rng.next())
        case 15:
            return .dapData(id: rng.next(), data: genText(&rng))
        case 16:
            return .dapStderr(id: rng.next(), data: genText(&rng))
        default:
            return .searchResult(id: rng.next(), hit: genSearchHit(&rng))
        }
    }

    private func genBytes(_ rng: inout SplitMix64, maxLength: Int) -> [UInt8] {
        let length = Int(rng.next() % UInt64(maxLength + 1))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(length)
        for _ in 0..<length {
            bytes.append(UInt8(truncatingIfNeeded: rng.next()))
        }
        return bytes
    }

    // Port of proptest_roundtrip.rs::request_roundtrips
    func testRequestRoundtrips() throws {
        let harness = PropertyHarness(seed: 0x5251_4553_545F_0001, runs: 256)
        try harness.check(
            { (rng: inout SplitMix64) -> Request in self.genRequest(&rng) },
            { req in
                let frame = encode(req)
                let decoded: (Request, Int)? = try decode(frame)
                let (back, used) = try XCTUnwrap(decoded)
                XCTAssertEqual(back, req)
                XCTAssertEqual(used, frame.count)
            })
    }

    // Port of proptest_roundtrip.rs::response_roundtrips
    func testResponseRoundtrips() throws {
        let harness = PropertyHarness(seed: 0x5251_4553_545F_0002, runs: 256)
        try harness.check(
            { (rng: inout SplitMix64) -> Response in self.genResponse(&rng) },
            { resp in
                let frame = encode(resp)
                let decoded: (Response, Int)? = try decode(frame)
                let (back, used) = try XCTUnwrap(decoded)
                XCTAssertEqual(back, resp)
                XCTAssertEqual(used, frame.count)
            })
    }

    // Port of proptest_roundtrip.rs::any_bytes_never_panic
    func testAnyBytesNeverPanic() {
        let harness = PropertyHarness(seed: 0x5251_4553_545F_0003, runs: 256)
        harness.check(
            { (rng: inout SplitMix64) -> [UInt8] in self.genBytes(&rng, maxLength: 256) },
            { data in
                do {
                    let decoded: (Request, Int)? = try decode(data)
                    if let (_, used) = decoded {
                        XCTAssertTrue(used >= 4 && used <= data.count)
                    }
                } catch is DecodeError {
                } catch {
                    XCTFail("unexpected error type: \(error)")
                }
                do {
                    let decoded: (Response, Int)? = try decode(data)
                    if let (_, used) = decoded {
                        XCTAssertTrue(used >= 4 && used <= data.count)
                    }
                } catch is DecodeError {
                } catch {
                    XCTFail("unexpected error type: \(error)")
                }
            })
    }

    // Port of proptest_roundtrip.rs::every_proper_prefix_needs_more_bytes
    func testEveryProperPrefixNeedsMoreBytes() throws {
        let harness = PropertyHarness(seed: 0x5251_4553_545F_0004, runs: 256)
        try harness.check(
            { (rng: inout SplitMix64) -> (Request, Int) in
                let request = self.genRequest(&rng)
                let cut = Int(rng.next() % 200)
                return (request, cut)
            },
            { request, cut in
                let frame = encode(request)
                let boundedCut = min(cut, max(frame.count - 1, 0))
                let prefix = frame[0..<boundedCut]
                let decoded: (Request, Int)? = try decode(prefix)
                XCTAssertNil(decoded)
            })
    }

    // Port of proptest_roundtrip.rs::negotiation_is_the_intersection
    func testNegotiationIsTheIntersection() {
        let harness = PropertyHarness(seed: 0x5251_4553_545F_0005, runs: 256)
        harness.check(
            { (rng: inout SplitMix64) -> (Capabilities, Capabilities) in
                let a = self.genCaps(&rng)
                let b = self.genCaps(&rng)
                return (a, b)
            },
            { a, b in
                let negotiated = negotiateCapabilities(a, b)
                for capability in Capability.all {
                    XCTAssertEqual(
                        capability.enabled(in: negotiated),
                        capability.enabled(in: a) && capability.enabled(in: b))
                }
                XCTAssertEqual(negotiateCapabilities(b, a), negotiated)
            })
    }
}
