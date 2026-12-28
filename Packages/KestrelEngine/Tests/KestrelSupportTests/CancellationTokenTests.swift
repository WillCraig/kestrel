import XCTest
@testable import KestrelSupport

final class CancellationTokenTests: XCTestCase {
    func testFreshTokenIsNotCancelled() {
        XCTAssertFalse(CancellationToken().isCancelled)
    }

    func testCancelIsIdempotent() {
        let token = CancellationToken()
        token.cancel()
        token.cancel()
        XCTAssertTrue(token.isCancelled)
    }

    func testClonesAndReferencesShareState() {
        let token = CancellationToken()
        let shared = token
        let clone = token.clone()
        XCTAssertFalse(token.isCancelled)
        shared.cancel()
        XCTAssertTrue(token.isCancelled)
        XCTAssertTrue(clone.isCancelled)
        XCTAssertTrue(clone === token)
    }

    func testCancelViaCloneVisibleOnOriginal() {
        let token = CancellationToken()
        token.clone().cancel()
        XCTAssertTrue(token.isCancelled)
    }

    func testDistinctTokensAreIndependent() {
        let token = CancellationToken()
        token.cancel()
        XCTAssertFalse(CancellationToken().isCancelled)
    }

    func testCrossThreadVisibility() {
        let token = CancellationToken()
        let queue = DispatchQueue.global()
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            token.cancel()
            semaphore.signal()
        }
        XCTAssertEqual(semaphore.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(token.isCancelled)
    }

    func testNativeFlagWord() {
        let token = CancellationToken()
        token.withNativeFlag { flag in
            XCTAssertEqual(flag.pointee, 0)
            token.cancel()
            XCTAssertNotEqual(flag.pointee, 0)
        }
        XCTAssertTrue(token.isCancelled)
    }
}
