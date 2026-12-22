// Port of pure tests from core/crates/remote/src/{exec,pty,lsp}.rs:
// lossy decoder, output batcher, size validation, signal/exit mapping,
// command/env resolution and config sanitization. Process-spawning tests
// are deferred to the daemon process/PTY slice.
import XCTest
import KestrelRemoteProto
import KestrelTestSupport
@testable import KestrelRemote

final class ExecPtyTests: XCTestCase {
    private func lossy(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    // core/crates/remote/src/exec.rs::decoder_passes_valid_text_through
    func testExecDecoderPassesValidTextThrough() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push(Array("hello ".utf8)), "hello ")
        XCTAssertEqual(decoder.push(Array("wörld\n".utf8)), "wörld\n")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_holds_split_multibyte_characters
    func testExecDecoderHoldsSplitMultibyteCharacters() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push([0xE2]), "")
        XCTAssertEqual(decoder.push([0x82]), "")
        XCTAssertEqual(decoder.push([0xAC]), "€")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_replaces_invalid_bytes_and_flushes_truncated_tail
    func testExecDecoderReplacesInvalidBytesAndFlushesTruncatedTail() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push([0xFF, UInt8(ascii: "a"), 0x80]), "\u{FFFD}a\u{FFFD}")
        XCTAssertEqual(decoder.push([0xE2, 0x82]), "")
        XCTAssertEqual(decoder.finish(), "\u{FFFD}")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_matches_oneshot_lossy_on_fixed_cases
    func testExecDecoderMatchesOneshotLossyOnFixedCases() {
        let cases: [[UInt8]] = [
            [],
            Array("plain ascii".utf8),
            Array("héllo € \u{1F600}".utf8),
            [0xF0, 0x9F, 0x98, 0x80],
            [0xF0, 0x9F, 0x98],
            [0xED, 0xA0, 0x80],
            [0xC0, 0xAF],
            Array("a".utf8) + [0xFF] + Array("b".utf8) + [0xFE] + Array("c".utf8),
            [0x61, 0xE2, 0x82, 0x62],
        ]
        for bytes in cases {
            let expected = lossy(bytes)
            var decoder = LossyUtf8Decoder()
            var got = decoder.push(bytes)
            got += decoder.finish()
            XCTAssertEqual(got, expected, "whole case \(bytes)")

            var byteDecoder = LossyUtf8Decoder()
            var byteGot = ""
            for byte in bytes {
                byteGot += byteDecoder.push([byte])
            }
            byteGot += byteDecoder.finish()
            XCTAssertEqual(byteGot, expected, "byte-by-byte case \(bytes)")
        }
    }

    // core/crates/remote/src/exec.rs::chunked_decoding_matches_oneshot_lossy
    func testChunkedDecodingMatchesOneshotLossy() {
        var rng = SplitMix64(seed: 0xC0FFEE)
        for _ in 0..<256 {
            let bytes = randomBytes(&rng, maxLen: 512)
            let expected = lossy(bytes)
            var decoder = LossyUtf8Decoder()
            var got = ""
            var at = 0
            let chunkCount = rng.nextInt(upperBound: 25)
            for _ in 0..<chunkCount where at < bytes.count {
                let size = rng.nextInt(upperBound: 64) + 1
                let end = min(at + size, bytes.count)
                got += decoder.push(Array(bytes[at..<end]))
                at = end
            }
            if at < bytes.count {
                got += decoder.push(Array(bytes[at...]))
            }
            got += decoder.finish()
            XCTAssertEqual(got, expected)
        }
    }

    // core/crates/remote/src/exec.rs::valid_utf8_survives_byte_by_byte
    func testValidUtf8SurvivesByteByByte() {
        var rng = SplitMix64(seed: 0x5EED)
        for _ in 0..<256 {
            let text = randomString(&rng, maxLen: 128)
            var decoder = LossyUtf8Decoder()
            var got = ""
            for byte in text.utf8 {
                got += decoder.push([byte])
            }
            got += decoder.finish()
            XCTAssertEqual(got, text)
        }
    }

    // core/crates/remote/src/pty.rs::decoder_passes_valid_text_through
    func testPtyDecoderPassesValidTextThrough() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push(Array("hello ".utf8)), "hello ")
        XCTAssertEqual(decoder.push(Array("wörld ✓".utf8)), "wörld ✓")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/pty.rs::decoder_holds_split_multibyte_characters
    func testPtyDecoderHoldsSplitMultibyteCharacters() {
        let input = "aé✓b"
        var decoder = LossyUtf8Decoder()
        var out = ""
        for byte in input.utf8 {
            out += decoder.push([byte])
        }
        out += decoder.finish()
        XCTAssertEqual(out, input)
    }

    // core/crates/remote/src/pty.rs::decoder_replaces_invalid_sequences_like_from_utf8_lossy
    func testPtyDecoderReplacesInvalidSequencesLikeLossy() {
        let inputs: [[UInt8]] = [
            [0xFF],
            [0x80, 0x80],
            Array("a".utf8) + [0xFF] + Array("b".utf8),
            [0xC3, 0x28],
            [0xE2, 0x82],
            [0xF0, 0x9F, 0x98],
            [0xED, 0xA0, 0x80] + Array("ok".utf8),
        ]
        for input in inputs {
            var decoder = LossyUtf8Decoder()
            var out = decoder.push(input)
            out += decoder.finish()
            XCTAssertEqual(out, lossy(input), "input \(input)")
        }
    }

    // core/crates/remote/src/pty.rs::decoder_matches_one_shot_lossy_for_any_split
    func testPtyDecoderMatchesOneShotLossyForAnySplit() {
        var rng = SplitMix64(seed: 0xBEEF)
        for _ in 0..<256 {
            let bytes = randomBytes(&rng, maxLen: 256)
            var points: [Int] = []
            let count = rng.nextInt(upperBound: 8)
            for _ in 0..<count {
                let p = min(rng.nextInt(upperBound: 256), bytes.count)
                points.append(p)
            }
            points.sort()
            var uniquePoints: [Int] = []
            for p in points where uniquePoints.last != p {
                uniquePoints.append(p)
            }
            var decoder = LossyUtf8Decoder()
            var out = ""
            var prev = 0
            for point in uniquePoints {
                out += decoder.push(Array(bytes[prev..<point]))
                prev = point
            }
            out += decoder.push(Array(bytes[prev...]))
            out += decoder.finish()
            XCTAssertEqual(out, lossy(bytes))
        }
    }

    // core/crates/remote/src/pty.rs::decoder_is_identity_on_valid_utf8_fed_byte_by_byte
    func testPtyDecoderIsIdentityOnValidUtf8ByteByByte() {
        var rng = SplitMix64(seed: 0x1234)
        for _ in 0..<256 {
            let text = randomString(&rng, maxLen: 40)
            var decoder = LossyUtf8Decoder()
            var out = ""
            for byte in text.utf8 {
                out += decoder.push([byte])
            }
            out += decoder.finish()
            XCTAssertEqual(out, text)
        }
    }

    // core/crates/remote/src/pty.rs::batcher_flushes_at_max_bytes_and_on_flush_and_finish
    func testBatcherFlushesAtMaxBytesAndOnFlushAndFinish() {
        var batcher = OutputBatcher(maxBytes: 4)
        XCTAssertNil(batcher.push(Array("ab".utf8)))
        XCTAssertEqual(batcher.push(Array("cd".utf8)), "abcd")
        XCTAssertNil(batcher.push(Array("e".utf8)))
        XCTAssertEqual(batcher.flush(), "e")
        XCTAssertNil(batcher.flush())
        XCTAssertNil(batcher.push(Array("fg".utf8)))
        XCTAssertEqual(batcher.finish(), "fg")
        XCTAssertNil(batcher.finish())
    }

    // core/crates/remote/src/pty.rs::batcher_holds_split_characters_across_flushes
    func testBatcherHoldsSplitCharactersAcrossFlushes() {
        var batcher = OutputBatcher(maxBytes: 1024)
        var bytes = Array("a\u{2713}".utf8)
        let rest = Array(bytes[2...])
        bytes = Array(bytes[..<2])
        XCTAssertNil(batcher.push(bytes))
        XCTAssertEqual(batcher.flush(), "a")
        XCTAssertNil(batcher.push(rest))
        XCTAssertEqual(batcher.finish(), "\u{2713}")
    }

    // core/crates/remote/src/pty.rs::batcher_clamps_zero_max_bytes
    func testBatcherClampsZeroMaxBytes() {
        var batcher = OutputBatcher(maxBytes: 0)
        XCTAssertEqual(batcher.threshold, 1)
        XCTAssertEqual(batcher.push([UInt8(ascii: "x")]), "x")
    }

    // core/crates/remote/src/pty.rs::batcher_concat_equals_one_shot_lossy
    func testBatcherConcatEqualsOneShotLossy() {
        var rng = SplitMix64(seed: 0xF00D)
        for _ in 0..<256 {
            let bytes = randomBytes(&rng, maxLen: 512)
            let maxBytes = rng.nextInt(upperBound: 63) + 1
            let flushEvery = rng.nextInt(upperBound: 8) + 1
            var batcher = OutputBatcher(maxBytes: maxBytes)
            var out = ""
            var index = 0
            var chunkStart = 0
            while chunkStart < bytes.count {
                let chunkEnd = min(chunkStart + 7, bytes.count)
                if let text = batcher.push(Array(bytes[chunkStart..<chunkEnd])) {
                    out += text
                }
                if index % flushEvery == 0, let text = batcher.flush() {
                    out += text
                }
                index += 1
                chunkStart = chunkEnd
            }
            if let text = batcher.finish() { out += text }
            XCTAssertEqual(out, lossy(bytes))
        }
    }

    // core/crates/remote/src/pty.rs::validate_size_rejects_zero_dimensions
    func testValidateSizeRejectsZeroDimensions() {
        XCTAssertNoThrow(try validateSize(cols: 1, rows: 1))
        XCTAssertNoThrow(try validateSize(cols: UInt16.max, rows: UInt16.max))
        XCTAssertThrowsError(try validateSize(cols: 0, rows: 24)) { error in
            XCTAssertEqual(error as? PtyError, .invalidSize(cols: 0, rows: 24))
        }
        XCTAssertThrowsError(try validateSize(cols: 80, rows: 0)) { error in
            XCTAssertEqual(error as? PtyError, .invalidSize(cols: 80, rows: 0))
        }
        XCTAssertEqual(PtyError.invalidSize(cols: 0, rows: 0).errorCode, .invalidInput)
        XCTAssertEqual(PtyError.notFound(1).errorCode, .notFound)
        XCTAssertEqual(PtyError.spawnFailed("x").errorCode, .io)
    }

    // core/crates/remote/src/pty.rs::signal_numbers_match_posix_stable_names
    func testSignalNumbersMatchPosixStableNames() {
        XCTAssertEqual(signalNumber("Hangup"), 1)
        XCTAssertEqual(signalNumber("Interrupt"), 2)
        XCTAssertEqual(signalNumber("Killed"), 9)
        XCTAssertEqual(signalNumber("Segmentation fault"), 11)
        XCTAssertEqual(signalNumber("Terminated"), 15)
        XCTAssertEqual(signalNumber("SIGHUP"), 1)
        XCTAssertEqual(signalNumber("SIGTERM"), 15)
        XCTAssertEqual(signalNumber("SIGHUP: Hangup"), 1)
        XCTAssertEqual(signalNumber("Hangup (SIGHUP)"), 1)
        XCTAssertEqual(signalNumber("hangup"), 1)
        XCTAssertEqual(signalNumber("SIGTERM: Terminated"), 15)
        XCTAssertEqual(signalNumber("Signal 1"), 1)
        XCTAssertEqual(signalNumber("Signal 15"), 15)
        XCTAssertEqual(signalNumber("Signal 30"), 30)
        XCTAssertNil(signalNumber("User defined signal 1"))
        XCTAssertNil(signalNumber("SIGUSR1"))
        XCTAssertNil(signalNumber("Nonsense"))
        XCTAssertNil(signalNumber("Signal 999"))
    }

    // core/crates/remote/src/pty.rs::exit_code_mapping_covers_codes_and_signals
    func testExitCodeMappingCoversCodesAndSignals() {
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(exitCode: 3)), 3)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(exitCode: 0)), 0)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "Hangup")), 129)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "Terminated")), 143)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "Killed")), 137)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "SIGHUP")), 129)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "Signal 15")), 143)
        XCTAssertEqual(exitCodeForStatus(PtyExitStatus(signal: "Mystery")), 1)
    }

    // core/crates/remote/src/pty.rs::resolve_program_prefers_explicit_then_request_shell
    func testResolveProgramPrefersExplicitThenRequestShell() {
        let env = [EnvEntry(key: "SHELL", value: "/bin/request-shell")]
        XCTAssertEqual(
            resolveProgram(command: "/bin/explicit", env: env, daemonShell: "/bin/daemon"),
            "/bin/explicit")
        XCTAssertEqual(
            resolveProgram(command: nil, env: env, daemonShell: "/bin/daemon"),
            "/bin/request-shell")
        let empty = [EnvEntry(key: "SHELL", value: "")]
        XCTAssertEqual(
            resolveProgram(command: nil, env: empty, daemonShell: "/bin/daemon"),
            "/bin/daemon")
        XCTAssertFalse(resolveProgram(command: nil, env: empty, daemonShell: nil).isEmpty)
        // Last non-empty SHELL entry wins.
        let layered = [
            EnvEntry(key: "SHELL", value: "/bin/first"),
            EnvEntry(key: "SHELL", value: "/bin/second"),
        ]
        XCTAssertEqual(resolveProgram(command: nil, env: layered, daemonShell: nil), "/bin/second")
    }

    // core/crates/remote/src/pty.rs::build_command_layers_env_and_defaults_term
    func testBuildCommandLayersEnvAndDefaultsTerm() {
        let env = [
            EnvEntry(key: "TERM", value: "vt100"),
            EnvEntry(key: "KESTREL_TEST_MARKER", value: "present"),
        ]
        let spec = buildCommand(
            command: "/bin/sh", args: [], cwd: "/tmp", env: env,
            inheritedEnv: ["PATH": "/usr/bin"])
        XCTAssertEqual(spec.envValue("TERM"), "vt100")
        XCTAssertEqual(spec.envValue("KESTREL_TEST_MARKER"), "present")
        XCTAssertEqual(spec.cwd, "/tmp")
        XCTAssertEqual(spec.program, "/bin/sh")

        let plain = buildCommand(
            command: "/bin/sh", args: [], cwd: nil, env: [], inheritedEnv: [:])
        XCTAssertEqual(plain.envValue("TERM"), "xterm-256color")
        let inherited = buildCommand(
            command: "/bin/sh", args: [], cwd: nil, env: [], inheritedEnv: ["TERM": "vt220"])
        XCTAssertEqual(inherited.envValue("TERM"), "vt220")
    }

    // core/crates/remote/src/pty.rs::config_is_sanitized
    func testPtyConfigIsSanitized() {
        let config = PtyConfig(
            maxSessions: 0,
            batchMaxBytes: 0,
            batchWindow: .zero,
            readerChunkBytes: 0,
            readerQueueCapacity: 0,
            inputQueueCapacity: 0
        ).sanitized()
        XCTAssertEqual(config.maxSessions, 1)
        XCTAssertEqual(config.batchMaxBytes, 1)
        XCTAssertEqual(config.readerChunkBytes, 1)
        XCTAssertEqual(config.readerQueueCapacity, 1)
        XCTAssertEqual(config.inputQueueCapacity, 1)
        XCTAssertEqual(config.batchWindow, .zero)
        XCTAssertEqual(PtyConfig.default.maxSessions, 32)
        XCTAssertEqual(PtyConfig.default.batchMaxBytes, 16 * 1024)
        XCTAssertEqual(PtyConfig.default.batchWindow, .milliseconds(2))
    }

    // core/crates/remote/src/pty.rs::unknown_session_operations_fail_cleanly_without_a_manager
    // (pure validation/error-mapping portion; manager registry operations
    // land with the PTY process slice).
    func testPtyErrorMappingsWithoutManager() {
        XCTAssertEqual(PtyError.notFound(9).errorCode, .notFound)
        XCTAssertEqual(PtyError.duplicateId(9).errorCode, .invalidInput)
        XCTAssertEqual(PtyError.inputQueueFull(9).errorCode, .internal)
        XCTAssertEqual(PtyError.tooManySessions(max: 32).errorCode, .internal)
        XCTAssertEqual(PtyError.resizeFailed("x").errorCode, .io)
        XCTAssertEqual(PtyError.forbidden("x").errorCode, .forbidden)
        XCTAssertEqual(
            PtyError.notFound(9).toResponse(id: 9),
            .error(id: 9, code: .notFound, message: "no pty session with id 9"))
    }

    // core/crates/remote/src/lsp.rs::config_is_sanitized
    func testLspConfigIsSanitized() {
        let config = LspConfig(
            maxSessions: 0,
            readerChunkBytes: 0,
            readerQueueCapacity: 0,
            inputQueueCapacity: 0,
            shutdownGrace: .zero,
            exitDrainGrace: .zero
        ).sanitized()
        XCTAssertEqual(config.maxSessions, 1)
        XCTAssertEqual(config.readerChunkBytes, 1)
        XCTAssertEqual(config.readerQueueCapacity, 1)
        XCTAssertEqual(config.inputQueueCapacity, 1)
        XCTAssertEqual(LspConfig.default.maxSessions, 16)
        XCTAssertEqual(LspConfig.default.shutdownGrace, .seconds(2))
        XCTAssertEqual(LspConfig.default.exitDrainGrace, .seconds(1))
    }

    // core/crates/remote/src/lsp.rs::unknown_session_operations_fail_cleanly
    // (pure error-mapping portion; manager operations land with the LSP
    // process slice).
    func testLspErrorMappingsWithoutManager() {
        XCTAssertEqual(LspError.duplicateId(1).errorCode, .invalidInput)
        XCTAssertEqual(LspError.notFound(1).errorCode, .notFound)
        XCTAssertEqual(LspError.spawnFailed("x").errorCode, .io)
        XCTAssertEqual(LspError.inputQueueFull(1).errorCode, .internal)
        XCTAssertEqual(LspError.tooManySessions(max: 2).errorCode, .internal)
        XCTAssertEqual(LspError.forbidden("x").errorCode, .forbidden)
        XCTAssertEqual(
            LspError.notFound(1).toResponse(id: 1),
            .error(id: 1, code: .notFound, message: "no lsp session with id 1"))
    }

    // core/crates/remote/src/lsp.rs::empty_program_is_a_terminal_spawn_error
    func testLspEmptyProgramIsATerminalSpawnError() {
        XCTAssertThrowsError(try validateLspProgram("")) { error in
            guard case LspError.spawnFailed = error else {
                XCTFail("expected SpawnFailed, got \(error)")
                return
            }
            XCTAssertEqual(LspError.spawnFailed("x").errorCode, .io)
            XCTAssertEqual(
                LspError.spawnFailed("program is empty").toResponse(id: 3),
                .error(id: 3, code: .io, message: "failed to start language server: program is empty"))
        }
        XCTAssertNoThrow(try validateLspProgram("/usr/bin/sourcekit-lsp"))
    }
}
