// Port of core/crates/remote-proto/tests/golden.rs.
// Golden JSON fixtures pin the protocol wire shape byte-for-byte.
import XCTest
@testable import KestrelRemoteProto

final class GoldenTests: XCTestCase {
    private static func allCaps() -> Capabilities {
        Capabilities(
            exec: true, pty: true, lsp: true, fsRead: true,
            fsWrite: true, fsWatch: true, search: true, fsMutate: true,
            dap: true
        )
    }

    private func requests() -> [(String, Request)] {
        let caps = Self.allCaps()
        return [
            (
                "hello",
                .hello(
                    id: 1, protocol: 1, version: "0.1.0", capabilities: caps,
                    authToken: nil)
            ),
            (
                "hello_auth_token",
                .hello(
                    id: 1, protocol: 1, version: "0.1.0", capabilities: caps,
                    authToken: "test-token-0123456789")
            ),
            (
                "exec",
                .exec(
                    id: 7, program: "cargo", args: ["build", "--release"],
                    cwd: "/work/app",
                    env: [EnvEntry(key: "CARGO_TERM_COLOR", value: "never")],
                    stdin: nil, timeoutMs: nil)
            ),
            (
                "exec_stdin_timeout",
                .exec(
                    id: 8, program: "python3", args: ["-u", "day01.py"],
                    cwd: "/work/aoc", env: [], stdin: "1,2,3\n", timeoutMs: 30_000)
            ),
            ("cancel", .cancel(id: 9, target: 7)),
            (
                "pty_open",
                .ptyOpen(
                    id: 11, command: "/bin/zsh", args: ["-l"], cwd: "/work/app",
                    env: [], cols: 120, rows: 40)
            ),
            ("pty_input", .ptyInput(id: 11, data: "ls -la\n")),
            ("pty_resize", .ptyResize(id: 11, cols: 80, rows: 24)),
            ("pty_close", .ptyClose(id: 11)),
            (
                "lsp_spawn",
                .lspSpawn(
                    id: 21, program: "rust-analyzer", args: [], cwd: "/work/app", env: [])
            ),
            ("lsp_data_req", .lspData(id: 21, data: "Content-Length: 2\r\n\r\n{}")),
            ("lsp_close", .lspClose(id: 21)),
            // DAP debug adapter channel (issue #194).
            (
                "dap_spawn",
                .dapSpawn(
                    id: 51, program: "lldb-dap", args: [], cwd: "/work/app", env: [])
            ),
            ("dap_data_req", .dapData(id: 51, data: "Content-Length: 2\r\n\r\n{}")),
            ("dap_close", .dapClose(id: 51)),
            (
                "fs_read",
                .fsRead(
                    id: 31, path: "/work/app/src/main.rs", offset: 4096, maxBytes: 8192)
            ),
            (
                "fs_write",
                .fsWrite(
                    id: 32, path: "/work/app/src/main.rs", data: "fn main() {}\n",
                    atomic: true)
            ),
            (
                "fs_list",
                .fsList(id: 33, path: "/work/app/src", includeHidden: false)
            ),
            ("fs_stat", .fsStat(id: 34, path: "/work/app/Cargo.toml")),
            (
                "fs_watch",
                .fsWatch(id: 35, path: "/work/app/src", recursive: true)
            ),
            // Protocol v2 filesystem mutations (issue #515).
            (
                "fs_copy",
                .fsCopy(
                    id: 36, path: "/work/app/src/Day14.java",
                    to: "/work/app/src/Day15.java", overwrite: false)
            ),
            (
                "fs_rename",
                .fsRename(
                    id: 37, path: "/work/app/src/Day15.java",
                    to: "/work/app/src/Day15b.java", overwrite: true)
            ),
            (
                "fs_create_dir",
                .fsCreateDir(id: 38, path: "/work/app/inputs", all: true)
            ),
            (
                "fs_remove",
                .fsRemove(id: 39, path: "/work/app/src/Old.java")
            ),
            (
                "search",
                .search(
                    id: 41, root: "/work/app", pattern: "fn main", regex: false,
                    caseSensitive: true, glob: "*.rs", maxResults: 100)
            ),
        ]
    }

    private func responses() -> [(String, Response)] {
        let caps = Self.allCaps()
        return [
            (
                "pong",
                .pong(id: 1, protocol: 1, version: "0.1.0", capabilities: caps)
            ),
            ("ack", .ack(id: 32)),
            (
                "output",
                .output(id: 7, stream: .stderr, data: "error: boom\n")
            ),
            ("exit", .exit(id: 7, code: 101)),
            (
                "error",
                .error(id: 41, code: .notFound, message: "no such file")
            ),
            ("pty_opened", .ptyOpened(id: 11)),
            ("pty_output", .ptyOutput(id: 11, data: "$ ls\r\n")),
            ("lsp_spawned", .lspSpawned(id: 21)),
            ("lsp_data_resp", .lspData(id: 21, data: "Content-Length: 2\r\n\r\n{}")),
            ("dap_spawned", .dapSpawned(id: 51)),
            ("dap_data_resp", .dapData(id: 51, data: "Content-Length: 2\r\n\r\n{}")),
            ("dap_stderr_resp", .dapStderr(id: 51, data: "warning: adapter log\n")),
            (
                "fs_read_result",
                .fsReadResult(
                    id: 31, path: "/work/app/src/main.rs", data: "fn main() {}\n",
                    eof: true)
            ),
            (
                "fs_list_result",
                .fsListResult(
                    id: 33, path: "/work/app/src",
                    entries: [
                        FsEntry(
                            name: "main.rs", path: "/work/app/src/main.rs", kind: .file,
                            size: 128, modifiedUnixSecs: 1_700_000_000),
                        FsEntry(
                            name: "nested", path: "/work/app/src/nested",
                            kind: .directory, size: nil, modifiedUnixSecs: nil),
                    ])
            ),
            (
                "fs_stat_result",
                .fsStatResult(
                    id: 34,
                    stat: FsStat(
                        path: "/work/app/Cargo.toml", kind: .file, size: 512,
                        modifiedUnixSecs: 1_700_000_100, readonly: false))
            ),
            (
                "fs_watch_event",
                .fsWatchEvent(
                    id: 35,
                    event: .renamed(from: "/work/app/src/a.rs", to: "/work/app/src/b.rs"))
            ),
            (
                "search_result",
                .searchResult(
                    id: 41,
                    hit: SearchHit(
                        path: "/work/app/src/main.rs", line: 3, column: 1,
                        text: "fn main() {}"))
            ),
        ]
    }

    private func check<T: WireMessage & Equatable>(_ name: String, _ value: T) throws {
        let pretty = encodeJSON(value, pretty: true)
        let fixture = try TestFixtures.string("\(name).json")
        XCTAssertEqual(
            TestFixtures.trimEnd(pretty), TestFixtures.trimEnd(fixture),
            "golden fixture \(name) drifted")
        let decoded: T = try decodeJSON(fixture)
        XCTAssertEqual(decoded, value, "fixture \(name) must decode to the typed value")
    }

    // Port of golden.rs::golden_request_fixtures
    func testGoldenRequestFixtures() throws {
        for (name, request) in requests() {
            try check(name, request)
        }
    }

    // Port of golden.rs::golden_response_fixtures
    func testGoldenResponseFixtures() throws {
        for (name, response) in responses() {
            try check(name, response)
        }
    }

    // Port of golden.rs::every_v1_message_has_a_golden_fixture
    func testEveryV1MessageHasAGoldenFixture() throws {
        let onDisk = try FileManager.default
            .contentsOfDirectory(atPath: TestFixtures.directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var expected = requests().map { "\($0.0).json" }
            + responses().map { "\($0.0).json" }
        expected.sort()
        XCTAssertEqual(onDisk, expected)
    }

    // Swift additional coverage: decode returns need-more-bytes on every
    // proper prefix of every golden message frame.
    func testEveryProperPrefixOfGoldenFramesNeedsMoreBytes() throws {
        for (name, request) in requests() {
            let frame = encode(request)
            for cut in 0..<frame.count {
                let decoded: (Request, Int)? = try decode(frame[0..<cut])
                XCTAssertNil(decoded, "\(name) request prefix \(cut) should need more bytes")
            }
        }
        for (name, response) in responses() {
            let frame = encode(response)
            for cut in 0..<frame.count {
                let decoded: (Response, Int)? = try decode(frame[0..<cut])
                XCTAssertNil(decoded, "\(name) response prefix \(cut) should need more bytes")
            }
        }
    }
}
