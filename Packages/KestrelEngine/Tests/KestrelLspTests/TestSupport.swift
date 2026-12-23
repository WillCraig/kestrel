// Shared test helpers for the KestrelLsp test target.
import Foundation
import KestrelTestSupport
import XCTest

@testable import KestrelLsp

/// In-memory byte duplex implementing the LspByteStream seam.
final class InMemoryEndpoint: LspByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [UInt8] = []
    private var waiters: [CheckedContinuation<[UInt8]?, Never>] = []
    private var eof = false
    private var peer: InMemoryEndpoint?

    static func makePair() -> (InMemoryEndpoint, InMemoryEndpoint) {
        let a = InMemoryEndpoint()
        let b = InMemoryEndpoint()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    func deliver(_ bytes: [UInt8]) {
        var wake: CheckedContinuation<[UInt8]?, Never>?
        var payload: [UInt8] = []
        withLocked(lock) {
            if eof { return }
            if !waiters.isEmpty {
                let waiter = waiters.removeFirst()
                payload = inbox + bytes
                inbox = []
                wake = waiter
            } else {
                inbox.append(contentsOf: bytes)
            }
        }
        if let wake {
            wake.resume(returning: payload)
        }
    }

    private func markEof() {
        var wake: [CheckedContinuation<[UInt8]?, Never>] = []
        withLocked(lock) {
            eof = true
            wake = waiters
            waiters = []
        }
        for waiter in wake { waiter.resume(returning: nil) }
    }

    func close() {
        markEof()
        peer?.markEof()
    }

    var bufferedCount: Int {
        withLocked(lock) { inbox.count }
    }

    func readChunk() async throws -> [UInt8]? {
        await withCheckedContinuation { continuation in
            var immediate: [UInt8]?
            var finished = false
            var shouldWait = false
            withLocked(lock) {
                if !inbox.isEmpty {
                    immediate = inbox
                    inbox = []
                } else if eof {
                    finished = true
                } else {
                    waiters.append(continuation)
                    shouldWait = true
                }
            }
            if shouldWait { return }
            if let immediate {
                continuation.resume(returning: immediate)
            } else if finished {
                continuation.resume(returning: nil)
            }
        }
    }

    func writeChunk(_ bytes: [UInt8]) async throws {
        peer?.deliver(bytes)
    }

    func flushChunk() async throws {}

    func shutdownStream() async {
        close()
    }
}

final class TestTimeoutError: Error {}

func serverNext(
    _ server: LspTransport<InMemoryEndpoint, InMemoryEndpoint>
) async throws -> LspJSON {
    guard let value = try await server.recv() else {
        throw TestTimeoutError()
    }
    return value
}

func makeClientPair(
    handler: any LspHandler
) -> (LspClient, LspTransport<InMemoryEndpoint, InMemoryEndpoint>) {
    let (client, server, _) = makeClientPairWithEndpoints(handler: handler)
    return (client, server)
}

func makeClientPairWithEndpoints(
    handler: any LspHandler
) -> (LspClient, LspTransport<InMemoryEndpoint, InMemoryEndpoint>, InMemoryEndpoint) {
    let (clientEndpoint, serverEndpoint) = InMemoryEndpoint.makePair()
    let client = LspClient(reader: clientEndpoint, writer: clientEndpoint, handler: handler)
    let server = LspTransport(reader: serverEndpoint, writer: serverEndpoint)
    return (client, server, serverEndpoint)
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

func randomPrintable(_ rng: inout SplitMix64, maxLen: Int) -> String {
    let length = rng.nextInt(upperBound: maxLen + 1)
    var scalars = String.UnicodeScalarView()
    for _ in 0..<length {
        let value = 0x20 + rng.nextInt(upperBound: 95)
        scalars.append(Unicode.Scalar(value)!)
    }
    return String(scalars)
}

func randomBytes(_ rng: inout SplitMix64, maxLen: Int) -> [UInt8] {
    let length = rng.nextInt(upperBound: maxLen + 1)
    return (0..<length).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
}

func pos(_ line: Int, _ character: Int) -> Position {
    Position(line: line, character: character)
}

func range(_ sl: Int, _ sc: Int, _ el: Int, _ ec: Int) -> LspRange {
    LspRange(start: pos(sl, sc), end: pos(el, ec))
}
