// Port of pure tests from core/crates/remote/src/client/{host,backoff,
// bootstrap,channel,transport,known_hosts}.rs. Tests requiring a fake SSH
// server (client/tests.rs, config.rs key parsing) are deferred to the SSH
// transport slice.
import XCTest
import CryptoKit
import KestrelRemoteProto
import KestrelTestSupport
@testable import KestrelRemote

final class ClientTests: XCTestCase {
    // MARK: - host.rs

    // core/crates/remote/src/client/host.rs::parses_linux_x86_64
    func testParsesLinuxX86_64() {
        let host = try! HostInfo.parseUnameSm("Linux x86_64\n")
        XCTAssertEqual(host, HostInfo(os: .linux, arch: .x86_64))
        XCTAssertEqual(host.targetTriple, "x86_64-unknown-linux-gnu")
    }

    // core/crates/remote/src/client/host.rs::parses_darwin_arm64
    func testParsesDarwinArm64() {
        let host = try! HostInfo.parseUnameSm("Darwin arm64")
        XCTAssertEqual(host.os, .macos)
        XCTAssertEqual(host.arch, .aarch64)
        XCTAssertEqual(host.targetTriple, "aarch64-apple-darwin")
    }

    // core/crates/remote/src/client/host.rs::parses_arch_aliases
    func testParsesArchAliases() {
        XCTAssertEqual(try! HostInfo.parseUnameSm("Linux amd64").arch, .x86_64)
        XCTAssertEqual(try! HostInfo.parseUnameSm("Linux aarch64\n").arch, .aarch64)
        XCTAssertEqual(
            try! HostInfo.parseUnameSm("Darwin x86_64").targetTriple, "x86_64-apple-darwin")
        XCTAssertEqual(
            try! HostInfo.parseUnameSm("Linux aarch64").targetTriple,
            "aarch64-unknown-linux-gnu")
    }

    // core/crates/remote/src/client/host.rs::rejects_unsupported_and_garbage
    func testRejectsUnsupportedAndGarbage() {
        for bad in ["", "Linux", "FreeBSD amd64", "Linux riscv64", "Plan9 arm64", "\n\n", "   "] {
            XCTAssertThrowsError(try HostInfo.parseUnameSm(bad), "expected error for \(bad)")
        }
    }

    // core/crates/remote/src/client/host.rs::daemon_version_parsing
    func testDaemonVersionParsing() {
        XCTAssertEqual(parseDaemonVersion("kestrel-remote 0.1.0\n"), "0.1.0")
        XCTAssertEqual(parseDaemonVersion("kestrel-remote 1.2.3"), "1.2.3")
        XCTAssertNil(parseDaemonVersion(""))
        XCTAssertNil(parseDaemonVersion("kestrel-remote"))
        XCTAssertNil(parseDaemonVersion("kestrel-remote \n"))
        XCTAssertNil(parseDaemonVersion("other-tool 0.1.0\n"))
        XCTAssertNil(parseDaemonVersion("kestrel-remote 0.1.0 extra\n"))
        XCTAssertEqual(parseDaemonVersion("kestrel-remote 0.2.0\nsecond line\n"), "0.2.0")
    }

    // core/crates/remote/src/client/host.rs::upgrade_matrix
    func testUpgradeMatrix() {
        XCTAssertTrue(needsUpgrade(installed: nil, desired: "0.2.0"))
        XCTAssertTrue(needsUpgrade(installed: "0.1.0", desired: "0.2.0"))
        XCTAssertFalse(needsUpgrade(installed: "0.2.0", desired: "0.2.0"))
        XCTAssertTrue(needsUpgrade(installed: "0.2.0", desired: "0.1.0"))
    }

    // core/crates/remote/src/client/host.rs::selects_exact_match_only
    func testSelectsExactMatchOnly() {
        let host = HostInfo(os: .macos, arch: .aarch64)
        let candidates = [
            DaemonBinary(os: .linux, arch: .aarch64, version: "0.2.0", bytes: Array("linux".utf8)),
            DaemonBinary(os: .macos, arch: .aarch64, version: "0.2.0", bytes: Array("mac".utf8)),
        ]
        XCTAssertEqual(try! selectDaemonBinary(host: host, candidates: candidates).bytes,
                       Array("mac".utf8))
        let missing = HostInfo(os: .linux, arch: .x86_64)
        XCTAssertThrowsError(try selectDaemonBinary(host: missing, candidates: candidates)) {
            error in
            guard case RemoteClientError.noMatchingDaemon(let os, let arch) = error else {
                XCTFail("expected NoMatchingDaemon, got \(error)")
                return
            }
            XCTAssertEqual(os, "linux")
            XCTAssertEqual(arch, "x86_64")
        }
    }

    // core/crates/remote/src/client/host.rs::shell_quoting
    func testShellQuoting() {
        XCTAssertEqual(shellQuote("plain"), "'plain'")
        XCTAssertEqual(shellQuote(""), "''")
        XCTAssertEqual(shellQuote("/a b/c"), "'/a b/c'")
        XCTAssertEqual(shellQuote("a'b"), "'a'\\''b'")
        XCTAssertEqual(shellQuote("'"), "''\\'''")
        XCTAssertEqual(shellQuote("$HOME/x"), "'$HOME/x'")
        XCTAssertEqual(shellQuote("a;rm -rf /"), "'a;rm -rf /'")
    }

    // core/crates/remote/src/client/host.rs::parent_dir
    func testParentDir() {
        XCTAssertEqual(remoteParentDir("/a/b/c"), "/a/b")
        XCTAssertEqual(remoteParentDir("/c"), "/")
        XCTAssertEqual(remoteParentDir("c"), ".")
        XCTAssertEqual(remoteParentDir("/a/"), "/a")
        XCTAssertEqual(remoteParentDir(""), ".")
    }

    // core/crates/remote/src/client/host.rs::uname_parse_never_panics
    func testUnameParseNeverPanics() {
        var rng = SplitMix64(seed: 0xAA01)
        for _ in 0..<256 {
            let string = randomString(&rng, maxLen: 128)
            _ = try? HostInfo.parseUnameSm(string)
        }
    }

    // core/crates/remote/src/client/host.rs::version_parse_never_panics
    func testVersionParseNeverPanics() {
        var rng = SplitMix64(seed: 0xAA02)
        for _ in 0..<256 {
            let string = randomString(&rng, maxLen: 128)
            _ = parseDaemonVersion(string)
        }
    }

    // core/crates/remote/src/client/host.rs::shell_quote_roundtrips_through_unquote
    func testShellQuoteRoundtripsThroughUnquote() {
        var rng = SplitMix64(seed: 0xAA03)
        for _ in 0..<256 {
            let string = randomString(&rng, maxLen: 128)
            let quoted = shellQuote(string)
            XCTAssertTrue(quoted.hasPrefix("'") && quoted.hasSuffix("'"))
            let inner = String(quoted.dropFirst().dropLast())
            let unquoted = inner.replacingOccurrences(of: "'\\''", with: "'")
            XCTAssertEqual(unquoted, string)
        }
    }

    // core/crates/remote/src/client/host.rs::parent_dir_never_panics
    func testParentDirNeverPanics() {
        var rng = SplitMix64(seed: 0xAA04)
        for _ in 0..<256 {
            let string = randomString(&rng, maxLen: 128)
            _ = remoteParentDir(string)
        }
    }

    // MARK: - backoff.rs

    // core/crates/remote/src/client/backoff.rs::delays_grow_exponentially_without_jitter
    func testDelaysGrowExponentiallyWithoutJitter() {
        let policy = BackoffPolicy(
            initial: .milliseconds(100), max: .seconds(60), multiplier: 2.0, jitter: 0.0)
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: 0.5), .milliseconds(100))
        XCTAssertEqual(policy.delay(attempt: 1, jitterFraction: 0.5), .milliseconds(200))
        XCTAssertEqual(policy.delay(attempt: 2, jitterFraction: 0.5), .milliseconds(400))
        XCTAssertEqual(policy.delay(attempt: 3, jitterFraction: 0.5), .milliseconds(800))
    }

    // core/crates/remote/src/client/backoff.rs::delays_cap_at_max
    func testDelaysCapAtMax() {
        let policy = BackoffPolicy.default
        XCTAssertEqual(policy.delay(attempt: 100, jitterFraction: 0.5), .seconds(30))
        XCTAssertEqual(policy.delay(attempt: UInt32.max, jitterFraction: 0.5), .seconds(30))
    }

    // core/crates/remote/src/client/backoff.rs::jitter_stays_within_bounds
    func testJitterStaysWithinBounds() {
        let policy = BackoffPolicy(
            initial: .milliseconds(1000), max: .seconds(3600), multiplier: 1.0, jitter: 0.2)
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: 0.0), .milliseconds(800))
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: 1.0), .milliseconds(1200))
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: 0.5), .milliseconds(1000))
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: 2.0), .milliseconds(1200))
        XCTAssertEqual(policy.delay(attempt: 0, jitterFraction: -1.0), .milliseconds(800))
        XCTAssertLessThanOrEqual(
            policy.delay(attempt: 0, jitterFraction: .nan), .milliseconds(1200))
    }

    // core/crates/remote/src/client/backoff.rs::jitter_never_exceeds_max
    func testJitterNeverExceedsMax() {
        let policy = BackoffPolicy(
            initial: .milliseconds(1000), max: .milliseconds(1500), multiplier: 2.0, jitter: 0.5)
        for attempt in UInt32(0)..<20 {
            XCTAssertLessThanOrEqual(
                policy.delay(attempt: attempt, jitterFraction: 1.0), .milliseconds(1500))
        }
    }

    // core/crates/remote/src/client/backoff.rs::generator_advances_and_resets
    func testGeneratorAdvancesAndResets() {
        let policy = BackoffPolicy(
            initial: .milliseconds(10), max: .seconds(60), multiplier: 2.0, jitter: 0.0)
        var backoff = Backoff(policy: policy, seed: 42)
        XCTAssertEqual(backoff.nextDelay(), .milliseconds(10))
        XCTAssertEqual(backoff.nextDelay(), .milliseconds(20))
        XCTAssertEqual(backoff.attempt, 2)
        backoff.reset()
        XCTAssertEqual(backoff.attempt, 0)
        XCTAssertEqual(backoff.nextDelay(), .milliseconds(10))
    }

    // core/crates/remote/src/client/backoff.rs::generator_is_deterministic_per_seed
    func testGeneratorIsDeterministicPerSeed() {
        let policy = BackoffPolicy.default
        var a = Backoff(policy: policy, seed: 7)
        var b = Backoff(policy: policy, seed: 7)
        for _ in 0..<16 {
            XCTAssertEqual(a.nextDelay(), b.nextDelay())
        }
    }

    // core/crates/remote/src/client/backoff.rs::delay_never_exceeds_max
    func testDelayNeverExceedsMax() {
        var rng = SplitMix64(seed: 0xBB01)
        for _ in 0..<256 {
            let attempt = UInt32(rng.nextInt(upperBound: 10_000))
            let fracRoll = rng.nextInt(upperBound: 10)
            let fraction: Double
            switch fracRoll {
            case 0: fraction = .nan
            case 1: fraction = .infinity
            case 2: fraction = -.infinity
            default: fraction = Double(rng.nextInt(upperBound: 2000)) / 1000.0 - 0.5
            }
            let initialMs = rng.nextInt(upperBound: 10_000)
            let maxMs = rng.nextInt(upperBound: 99_999) + 1
            let mult = 0.5 + Double(rng.nextInt(upperBound: 3501)) / 1000.0
            let jitter = Double(rng.nextInt(upperBound: 2001)) / 1000.0
            let policy = BackoffPolicy(
                initial: .milliseconds(Int64(initialMs)),
                max: .milliseconds(Int64(maxMs)),
                multiplier: mult,
                jitter: jitter)
            let delay = policy.delay(attempt: attempt, jitterFraction: fraction)
            XCTAssertLessThanOrEqual(delay, policy.max)
        }
    }

    // core/crates/remote/src/client/backoff.rs::next_delay_never_panics
    func testNextDelayNeverPanics() {
        var rng = SplitMix64(seed: 0xBB02)
        for _ in 0..<256 {
            let seed = rng.next()
            var backoff = Backoff(policy: .default, seed: seed)
            for _ in 0..<32 {
                _ = backoff.nextDelay()
            }
        }
        var zeroSeed = Backoff(policy: .default, seed: 0)
        _ = zeroSeed.nextDelay()
    }

    // MARK: - bootstrap.rs

    // core/crates/remote/src/client/bootstrap.rs::start_command_without_roots_is_unchanged
    func testStartCommandWithoutRootsIsUnchanged() {
        XCTAssertEqual(
            daemonStartCommand(path: "/home/u/.kestrel/bin/kestrel-remote", roots: []),
            "'/home/u/.kestrel/bin/kestrel-remote' --stdio")
    }

    // core/crates/remote/src/client/bootstrap.rs::start_command_appends_shell_quoted_roots
    func testStartCommandAppendsShellQuotedRoots() {
        let roots = [
            "/home/u/work/advent-of-code",
            "/home/u/my projects",
            "/home/u/a;b",
        ]
        XCTAssertEqual(
            daemonStartCommand(path: "/home/u/.kestrel/bin/kestrel-remote", roots: roots),
            "'/home/u/.kestrel/bin/kestrel-remote' --stdio "
                + "--root '/home/u/work/advent-of-code' "
                + "--root '/home/u/my projects' "
                + "--root '/home/u/a;b'")
    }

    func testRemoteDaemonPathAndHomeValidation() {
        XCTAssertEqual(
            remoteDaemonPath(remoteDir: nil, home: "/home/u"), "/home/u/.kestrel/bin/kestrel-remote")
        XCTAssertEqual(
            remoteDaemonPath(remoteDir: "/opt/remote/", home: "/home/u"),
            "/opt/remote/bin/kestrel-remote")
        XCTAssertEqual(try? validateRemoteHome("/home/u\n"), "/home/u")
        XCTAssertThrowsError(try validateRemoteHome("relative/path"))
        XCTAssertThrowsError(try validateRemoteHome("/home/with space"))
        XCTAssertThrowsError(try validateRemoteHome("/home/'quote"))
        XCTAssertThrowsError(try validateRemoteHome(""))
    }

    // MARK: - channel.rs

    private func pong(_ id: UInt64) -> Response {
        .pong(id: id, protocol: 0, version: "0.1.0", capabilities: Capabilities())
    }

    // core/crates/remote/src/client/channel.rs::decodes_frame_in_one_push
    func testDecodesFrameInOnePush() throws {
        var stream = FrameStream()
        stream.push(encode(pong(3)))
        let first: Response? = try stream.nextMessage()
        XCTAssertEqual(first, pong(3))
        XCTAssertEqual(stream.buffered, 0)
        let second: Response? = try stream.nextMessage()
        XCTAssertNil(second)
    }

    // core/crates/remote/src/client/channel.rs::decodes_multiple_frames_from_one_push
    func testDecodesMultipleFramesFromOnePush() throws {
        var bytes = encode(pong(1))
        bytes.append(contentsOf: encode(pong(2)))
        var stream = FrameStream()
        stream.push(bytes)
        let first: Response? = try stream.nextMessage()
        let second: Response? = try stream.nextMessage()
        XCTAssertEqual(first, pong(1))
        XCTAssertEqual(second, pong(2))
    }

    // core/crates/remote/src/client/channel.rs::waits_for_partial_frame
    func testWaitsForPartialFrame() throws {
        let bytes = encode(pong(9))
        var stream = FrameStream()
        var index = 0
        while index < bytes.count {
            let end = min(index + 3, bytes.count)
            stream.push(Array(bytes[index..<end]))
            index = end
        }
        let full: Response? = try stream.nextMessage()
        XCTAssertEqual(full, pong(9))

        var incremental = FrameStream()
        incremental.push(Array(bytes[..<5]))
        let early: Response? = try incremental.nextMessage()
        XCTAssertNil(early)
        XCTAssertEqual(incremental.buffered, 5)
        incremental.push(Array(bytes[5...]))
        let late: Response? = try incremental.nextMessage()
        XCTAssertEqual(late, pong(9))
    }

    // core/crates/remote/src/client/channel.rs::garbage_frame_is_protocol_error
    func testGarbageFrameIsProtocolError() {
        var stream = FrameStream()
        stream.push([0, 0, 0, 4, UInt8(ascii: "x"), UInt8(ascii: "x"),
                     UInt8(ascii: "x"), UInt8(ascii: "x")])
        XCTAssertThrowsError(try stream.nextMessage() as Response?) { error in
            guard case RemoteClientError.protocol = error else {
                XCTFail("expected protocol error, got \(error)")
                return
            }
        }
    }

    // core/crates/remote/src/client/channel.rs::oversized_frame_prefix_is_rejected
    func testOversizedFramePrefixIsRejected() {
        var stream = FrameStream()
        stream.push([0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertThrowsError(try stream.nextMessage() as Response?) { error in
            guard case RemoteClientError.protocol(.tooLarge) = error else {
                XCTFail("expected Protocol(tooLarge), got \(error)")
                return
            }
        }
    }

    // core/crates/remote/src/client/channel.rs::clear_drops_partial_frame
    func testClearDropsPartialFrame() throws {
        var stream = FrameStream()
        stream.push(Array(encode(pong(1))[..<4]))
        stream.clear()
        XCTAssertEqual(stream.buffered, 0)
        let message: Response? = try stream.nextMessage()
        XCTAssertNil(message)
    }

    // core/crates/remote/src/client/channel.rs::command_output_helpers
    func testCommandOutputHelpers() {
        let out = CommandOutput(
            status: 0, stdout: Array("hi".utf8) + [0xFF] + Array("\n".utf8), stderr: [])
        XCTAssertTrue(out.success)
        XCTAssertTrue(out.stdoutStr.hasPrefix("hi"))
        let failed = CommandOutput(status: 3, stdout: [], stderr: Array("boom".utf8))
        XCTAssertFalse(failed.success)
        XCTAssertEqual(failed.stderrStr, "boom")
    }

    // core/crates/remote/src/client/channel.rs::frame_request_rejects_oversize_instead_of_panicking
    func testFrameRequestRejectsOversizeInsteadOfTrapping() {
        let big = Request.fsWrite(
            id: 1, path: "big.txt", data: String(repeating: "x", count: 17 << 20), atomic: false)
        XCTAssertThrowsError(try frameRequest(big)) { error in
            guard case RemoteClientError.encode(.tooLarge) = error else {
                XCTFail("expected Encode(TooLarge), got \(error)")
                return
            }
        }
        let small = Request.fsWrite(id: 2, path: "small.txt", data: "hi", atomic: false)
        XCTAssertNoThrow(try frameRequest(small))
    }

    // core/crates/remote/src/client/channel.rs::arbitrary_bytes_never_panic
    func testArbitraryBytesNeverPanic() {
        var rng = SplitMix64(seed: 0xCC01)
        for _ in 0..<256 {
            let data = randomBytes(&rng, maxLen: 512)
            var stream = FrameStream()
            var at = 0
            while at < data.count {
                let end = min(at + 7, data.count)
                stream.push(Array(data[at..<end]))
                at = end
                _ = try? stream.nextMessage() as Response?
            }
            _ = try? stream.nextMessage() as Response?
        }
    }

    // core/crates/remote/src/client/channel.rs::split_frames_decode_identically
    func testSplitFramesDecodeIdentically() throws {
        var rng = SplitMix64(seed: 0xCC02)
        for _ in 0..<256 {
            let id = rng.next()
            let split = min(rng.nextInt(upperBound: 64), 63)
            let bytes = encode(pong(id))
            let cut = min(split, bytes.count)
            var stream = FrameStream()
            stream.push(Array(bytes[..<cut]))
            let early: Response? = try stream.nextMessage()
            if cut < bytes.count {
                XCTAssertNil(early)
            }
            stream.push(Array(bytes[cut...]))
            let rest: Response? = try stream.nextMessage()
            XCTAssertEqual(rest, pong(id))
        }
    }

    func testDiagnosticStderrKeepsBoundedTail() {
        var tail = DiagnosticStderr(maxBytes: 5)
        tail.append(Array("abc".utf8))
        XCTAssertEqual(tail.text, "abc")
        tail.append(Array("defg".utf8))
        XCTAssertEqual(tail.text, "cdefg")
    }

    // MARK: - transport.rs

    // core/crates/remote/src/client/transport.rs::exec_limits_default_caps_output_without_deadline
    func testExecLimitsDefaultCapsOutputWithoutDeadline() {
        let limits = ExecLimits.default
        XCTAssertEqual(limits.maxStdoutBytes, defaultMaxExecOutputBytes)
        XCTAssertEqual(limits.maxStderrBytes, defaultMaxExecOutputBytes)
        XCTAssertEqual(limits.timeout, .zero)
        let timed = limits.withTimeout(.seconds(3))
        XCTAssertEqual(timed.timeout, .seconds(3))
        XCTAssertEqual(timed.maxStdoutBytes, defaultMaxExecOutputBytes)
        let uncapped = timed.unboundedOutput()
        XCTAssertEqual(uncapped.maxStdoutBytes, 0)
        XCTAssertEqual(uncapped.maxStderrBytes, 0)
        XCTAssertEqual(uncapped.timeout, .seconds(3))
    }

    // core/crates/remote/src/client/transport.rs::permanent_failures_fail_fast
    func testPermanentFailuresFailFast() {
        XCTAssertTrue(isPermanentFailure(.authFailed))
        XCTAssertTrue(isPermanentFailure(.hostKeyRejected(fingerprint: "x")))
        XCTAssertTrue(isPermanentFailure(.hostKeyChanged(fingerprint: "x", line: 1)))
        XCTAssertFalse(isPermanentFailure(.timeout))
        XCTAssertFalse(isPermanentFailure(.closed))
    }

    // MARK: - known_hosts.rs

    private final class KnownHostsFixture {
        let root = TempRoot(label: "known-hosts")
        var path: String { root.join("known_hosts") }
    }

    private static var keyCounter: UInt64 = 0

    private func freshKey() -> RemoteHostKey {
        Self.keyCounter += 1
        var rng = SplitMix64(seed: 0x9000 + Self.keyCounter)
        var blob = [UInt8]()
        for _ in 0..<32 { blob.append(UInt8(truncatingIfNeeded: rng.next())) }
        return RemoteHostKey(algorithm: "ssh-ed25519", blob: blob)
    }

    // core/crates/remote/src/client/known_hosts.rs::strict_rejects_unknown_host
    func testStrictRejectsUnknownHost() throws {
        let fixture = KnownHostsFixture()
        let verifier = KnownHostsVerifier(strictPath: fixture.path)
        XCTAssertFalse(try verifier.verify(host: "host.local", port: 22, key: freshKey()))
    }

    // core/crates/remote/src/client/known_hosts.rs::accept_new_learns_then_matches
    func testAcceptNewLearnsThenMatches() throws {
        let fixture = KnownHostsFixture()
        let key = freshKey()
        let verifier = KnownHostsVerifier(path: fixture.path, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: key))
        let strict = KnownHostsVerifier(strictPath: fixture.path)
        XCTAssertTrue(try strict.verify(host: "host.local", port: 22, key: key))
        let contents = String(decoding: fixture.root.contents("known_hosts"), as: UTF8.self)
        XCTAssertTrue(contents.contains("host.local"), contents)
        XCTAssertTrue(contents.contains("ssh-ed25519"), contents)
    }

    // core/crates/remote/src/client/known_hosts.rs::reject_callback_leaves_file_untouched
    func testRejectCallbackLeavesFileUntouched() throws {
        let fixture = KnownHostsFixture()
        let verifier = KnownHostsVerifier(path: fixture.path, callback: RejectUnknownHost())
        XCTAssertFalse(try verifier.verify(host: "host.local", port: 22, key: freshKey()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.path))
    }

    // core/crates/remote/src/client/known_hosts.rs::callback_receives_host_port_and_fingerprint
    func testCallbackReceivesHostPortAndFingerprint() throws {
        final class Seen {
            var values: [(String, UInt16, String)] = []
        }
        let fixture = KnownHostsFixture()
        let seen = Seen()
        let callback = FnHostKeyCallback { host, port, fingerprint in
            seen.values.append((host, port, fingerprint))
            return true
        }
        let verifier = KnownHostsVerifier(path: fixture.path, callback: callback)
        let key = freshKey()
        XCTAssertTrue(try verifier.verify(host: "builder.lan", port: 2222, key: key))
        XCTAssertEqual(seen.values.count, 1)
        XCTAssertEqual(seen.values[0].0, "builder.lan")
        XCTAssertEqual(seen.values[0].1, 2222)
        XCTAssertEqual(seen.values[0].2, fingerprintOf(key))
    }

    // core/crates/remote/src/client/known_hosts.rs::changed_key_is_hard_error
    func testChangedKeyIsHardError() throws {
        let fixture = KnownHostsFixture()
        let first = freshKey()
        let verifier = KnownHostsVerifier(path: fixture.path, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: first))
        let impostor = freshKey()
        XCTAssertThrowsError(try verifier.verify(host: "host.local", port: 22, key: impostor)) {
            error in
            guard case RemoteClientError.hostKeyChanged(let fingerprint, let line) = error else {
                XCTFail("expected HostKeyChanged, got \(error)")
                return
            }
            XCTAssertEqual(fingerprint, fingerprintOf(impostor))
            XCTAssertGreaterThanOrEqual(line, 1)
        }
    }

    // core/crates/remote/src/client/known_hosts.rs::non_default_port_uses_bracket_form
    func testNonDefaultPortUsesBracketForm() throws {
        let fixture = KnownHostsFixture()
        let key = freshKey()
        let verifier = KnownHostsVerifier(path: fixture.path, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 2222, key: key))
        let contents = String(decoding: fixture.root.contents("known_hosts"), as: UTF8.self)
        XCTAssertTrue(contents.contains("[host.local]:2222"), contents)
        let strict = KnownHostsVerifier(strictPath: fixture.path)
        XCTAssertFalse(try strict.verify(host: "host.local", port: 22, key: key))
    }

    // core/crates/remote/src/client/known_hosts.rs::fixed_verifier_pins_fingerprint
    func testFixedVerifierPinsFingerprint() throws {
        let key = freshKey()
        let fp = fingerprintOf(key)
        let verifier = FixedHostKeyVerifier("SHA256:\(fp)")
        XCTAssertTrue(try verifier.verify(host: "anything", port: 22, key: key))
        XCTAssertFalse(try verifier.verify(host: "anything", port: 22, key: freshKey()))
        XCTAssertEqual(verifier.fingerprint, fp)
    }

    // core/crates/remote/src/client/known_hosts.rs::default_path_ends_with_ssh_known_hosts
    func testDefaultPathEndsWithSshKnownHosts() throws {
        let path = try KnownHostsVerifier.defaultPath(env: ["HOME": "/home/u"])
        XCTAssertTrue(path.hasSuffix(".ssh/known_hosts"), path)
        if let live = try? KnownHostsVerifier.defaultPath() {
            XCTAssertTrue(
                live.hasSuffix(".ssh/known_hosts") || live.hasSuffix(".ssh\\known_hosts"),
                live)
        }
        XCTAssertThrowsError(try KnownHostsVerifier.defaultPath(env: [:]))
    }

    // Extended pure parser coverage: wildcard patterns, negation, hashed
    // entries, rsa-sha2 canonical matching, comments and CRLF.
    func testKnownHostsParsingWildcardsHashedAndRSA() throws {
        let key = freshKey()
        let salt = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data("hashed.example".utf8), using: SymmetricKey(data: salt))
        let hashedHost = "|1|\(salt.base64EncodedString())|\(Data(mac).base64EncodedString())"
        let rsaBlob = Array(Data(base64Encoded: "AAAAB3NzaC1yc2EAAAADAQABAAABAQ==")!)
        let contents = """
            # comment\r
            *.example.com ssh-ed25519 \(key.base64Blob)\r
            !bad.example.com,*.example.com \(key.algorithm) \(key.base64Blob)\r
            \(hashedHost) ssh-ed25519 \(key.base64Blob)\r
            rsa.example rsa-sha2-256 \(Data(rsaBlob).base64EncodedString())\r
            """
        let parsed = KnownHostsFile(contents: contents)
        XCTAssertEqual(try parsed.check(host: "a.example.com", port: 22, key: key), .match)
        XCTAssertEqual(try parsed.check(host: "hashed.example", port: 22, key: key), .match)
        let rsaKey = RemoteHostKey(algorithm: "rsa-sha2-512", blob: rsaBlob)
        XCTAssertEqual(try parsed.check(host: "rsa.example", port: 22, key: rsaKey), .match)
        XCTAssertEqual(
            try parsed.check(host: "other.org", port: 22, key: key), .unknown)
        // Negated pattern excludes; changed algorithm/blob is a hard change.
        let excluded = KnownHostsFile(contents: "!bad.example.com,*.example.com ssh-ed25519 \(key.base64Blob)\n")
        XCTAssertEqual(try excluded.check(host: "bad.example.com", port: 22, key: key), .unknown)
        let changed = KnownHostsFile(contents: "host.local ssh-ed25519 \(key.base64Blob)\n")
        let other = freshKey()
        guard case .changed(let line) = try changed.check(
            host: "host.local", port: 22, key: other)
        else {
            XCTFail("expected changed")
            return
        }
        XCTAssertEqual(line, 1)
    }
}
