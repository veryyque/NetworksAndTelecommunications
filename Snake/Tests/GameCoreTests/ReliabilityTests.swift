import XCTest

@testable import Snakes

final class ReliabilityTests: XCTestCase {
    func testDuplicateAndExpiredRequests() {
        var replies = ReplyWindow()
        let response = Data([2])
        XCTAssertEqual(replies.lookup(7), .new)
        replies.commit(7, response: response)
        XCTAssertEqual(replies.lookup(7), .cached(response))
        replies.commit(1031, response: response)
        XCTAssertEqual(replies.lookup(7), .expired)
    }

    func testCatalogueEntriesExpireSeparately() {
        var directory = GameDirectory<Int>()
        let a = GameDirectory<Int>.Key(game: "A", master: Endpoint(address: "127.0.0.1", port: 10001))
        let b = GameDirectory<Int>.Key(game: "A", master: Endpoint(address: "127.0.0.1", port: 10002))
        let now = ContinuousClock.now
        directory.observe(1, key: a, at: now)
        directory.observe(2, key: b, at: now + .seconds(1))
        XCTAssertEqual(directory.active(at: now + .seconds(3)), [b: 2])
    }
}
