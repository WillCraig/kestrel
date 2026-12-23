import XCTest
import Foundation
@testable import KestrelGit

private final class StreamingTestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = 0
    private var bytes = 0
    private var error: Error?

    func recordChunk(_ count: Int) {
        lock.lock()
        chunks += 1
        bytes += count
        lock.unlock()
    }

    func setError(_ error: Error?) {
        lock.lock()
        self.error = error
        lock.unlock()
    }

    var snapshot: (chunks: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (chunks, bytes)
    }

    var capturedError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}

private func emptyUploadPackAdvertisement() throws -> [UInt8] {
    var body = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
    body += try encodePktLine(
        "\(GitHash.zeroOid()) capabilities^{}\0side-band-64k ofs-delta\n")
    body += flushPktLine
    return body
}

private func streamingTransport(maxResponseBytes: Int = SmartHTTPRemoteTransport.defaultMaxResponseBytes) -> SmartHTTPRemoteTransport {
    SmartHTTPRemoteTransport(timeout: 5, maxResponseBytes: maxResponseBytes)
}

/// Streaming HTTP response collection bounds, early abort and mid-body
/// cancellation coverage.
final class HTTPStreamingTests: XCTestCase {
    func testChunkedAdvertisementIsAssembledInOrder() throws {
        let advertisement = try emptyUploadPackAdvertisement()
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                streamingBody: { emit in
                    var offset = 0
                    while offset < advertisement.count {
                        let end = min(offset + 7, advertisement.count)
                        guard emit(Array(advertisement[offset..<end])) else { return }
                        offset = end
                    }
                })
        }
        defer { server.stop() }
        let repo = TestRepo(label: "http-stream-chunked")
        let handle = try Repository.open(
            repo.dir, remoteTransport: streamingTransport())
        let outcome = try handle.fetch(
            remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertTrue(outcome.refs.isEmpty)
        XCTAssertFalse(outcome.receivedPack)
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
    }

    func testContentLengthOverLimitRejectedBeforeBody() throws {
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                body: [UInt8](repeating: 0x41, count: 256))
        }
        defer { server.stop() }
        let repo = TestRepo(label: "http-stream-content-length")
        let handle = try Repository.open(
            repo.dir, remoteTransport: streamingTransport(maxResponseBytes: 64))
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("HTTP response size 256 exceeds the supported limit of 64 bytes"),
                message)
        }
        XCTAssertEqual(server.requests.count, 1)
    }

    func testStreamingBodyOverLimitAbortsEarly() throws {
        let totalChunks = 200
        let chunkSize = 1024
        let box = StreamingTestBox()
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                streamingBody: { emit in
                    let chunk = [UInt8](repeating: 0x42, count: chunkSize)
                    for _ in 0..<totalChunks {
                        guard emit(chunk) else { break }
                        box.recordChunk(chunk.count)
                        Thread.sleep(forTimeInterval: 0.004)
                    }
                })
        }
        defer { server.stop() }
        let repo = TestRepo(label: "http-stream-overflow")
        let handle = try Repository.open(
            repo.dir, remoteTransport: streamingTransport(maxResponseBytes: 256))
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("exceeds the supported limit of 256 bytes"), message)
        }
        let state = box.snapshot
        XCTAssertLessThan(
            state.bytes, totalChunks * chunkSize,
            "client must cancel the stream instead of draining the full body")
    }

    func testCancellationMidStreamingBodyIsPromptAndClosesConnection() throws {
        let totalChunks = 100
        let chunkSize = 256
        let box = StreamingTestBox()
        let firstChunkSent = DispatchSemaphore(value: 0)
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                streamingBody: { emit in
                    let chunk = [UInt8](repeating: 0x43, count: chunkSize)
                    for index in 0..<totalChunks {
                        guard emit(chunk) else { break }
                        box.recordChunk(chunk.count)
                        if index == 0 {
                            firstChunkSent.signal()
                        }
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                })
        }
        defer { server.stop() }

        let repo = TestRepo(label: "http-stream-cancel")
        let handle = try Repository.open(
            repo.dir, remoteTransport: streamingTransport())
        let cancel = CancelToken()
        let errorBox = StreamingTestBox()
        let done = expectation(description: "fetch finished")
        DispatchQueue.global().async {
            do {
                _ = try handle.fetch(
                    remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                    options: RemoteOptions(cancel: cancel))
                errorBox.setError(nil)
            } catch {
                errorBox.setError(error)
            }
            done.fulfill()
        }
        XCTAssertEqual(
            firstChunkSent.wait(timeout: .now() + 2), .success,
            "server should have streamed at least one chunk before cancellation")
        let cancelStart = Date()
        cancel.cancel()
        wait(for: [done], timeout: 2)
        let elapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertLessThan(elapsed, 0.5, "mid-body cancellation took \(elapsed)s")
        XCTAssertEqual(errorBox.capturedError as? GitError, .cancelled)
        XCTAssertLessThan(
            box.snapshot.bytes, totalChunks * chunkSize,
            "server should observe the closed connection before completing the stream")
    }
}
