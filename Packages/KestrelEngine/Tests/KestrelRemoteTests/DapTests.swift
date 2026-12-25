import XCTest
import KestrelRemoteProto
@testable import KestrelRemote

/// Pure DAP manager contracts (issue #194): error mapping, program
/// validation and config sanitization, mirroring the LSP pure tests.
final class DapTests: XCTestCase {
    func testDapErrorMappings() {
        XCTAssertEqual(DapError.duplicateId(1).errorCode, .invalidInput)
        XCTAssertEqual(DapError.notFound(1).errorCode, .notFound)
        XCTAssertEqual(DapError.spawnFailed("x").errorCode, .io)
        XCTAssertEqual(DapError.inputQueueFull(1).errorCode, .internal)
        XCTAssertEqual(DapError.tooManySessions(max: 2).errorCode, .internal)
        XCTAssertEqual(DapError.forbidden("x").errorCode, .forbidden)
        XCTAssertEqual(
            DapError.notFound(1).toResponse(id: 1),
            .error(id: 1, code: .notFound, message: "no dap session with id 1"))
        XCTAssertTrue(DapError.spawnFailed("boom").description.contains("debug adapter"))
        XCTAssertTrue(DapError.forbidden("outside").description.contains("debug adapter cwd"))
    }

    func testEmptyProgramIsATerminalSpawnError() {
        XCTAssertThrowsError(try validateDapProgram("")) { error in
            guard case DapError.spawnFailed = error else {
                return XCTFail("expected SpawnFailed, got \(error)")
            }
        }
        XCTAssertNoThrow(try validateDapProgram("/usr/bin/lldb-dap"))
        let response = DapError.spawnFailed("program is empty").toResponse(id: 3)
        guard case .error(let id, let code, let message) = response else {
            return XCTFail("expected terminal error, got \(response)")
        }
        XCTAssertEqual(id, 3)
        XCTAssertEqual(code, .io)
        XCTAssertTrue(message.contains("failed to start debug adapter"), message)
    }

    func testDapConfigIsSanitized() {
        let config = DapConfig(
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
        XCTAssertEqual(DapConfig.default.maxSessions, 8)
        XCTAssertEqual(DapConfig.default.readerChunkBytes, 8 * 1024)
        XCTAssertEqual(DapConfig.default.shutdownGrace, .seconds(2))
        XCTAssertEqual(DapConfig.default.exitDrainGrace, .seconds(1))
    }
}
