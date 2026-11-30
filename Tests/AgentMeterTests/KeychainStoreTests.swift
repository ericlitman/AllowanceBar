import XCTest
@testable import AgentMeter

final class KeychainStoreTests: XCTestCase {
    func testKeychainWritesAndRemovalsUpdateTheCache() {
        let account = "test-" + UUID().uuidString
        defer { KeychainStore.delete(account) }
        XCTAssertTrue(KeychainStore.set("first", account: account))
        XCTAssertEqual(KeychainStore.cachedValue(account) { nil }, "first")
        XCTAssertTrue(KeychainStore.set("second", account: account))
        XCTAssertEqual(KeychainStore.get(account), "second")
        XCTAssertTrue(KeychainStore.delete(account))
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
    }

    func testConcurrentKeychainReadsShareOnlyPositiveAnswers() {
        let account = "test-" + UUID().uuidString
        defer { KeychainStore.resetCache() }
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
        var reads = 0
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let value = KeychainStore.cachedValue(account) {
                reads += 1
                return "fixture"
            }
            XCTAssertEqual(value, "fixture")
        }
        XCTAssertEqual(reads, 1)
        KeychainStore.resetCache()
        XCTAssertNil(KeychainStore.cachedValue(account) { nil })
    }
}
