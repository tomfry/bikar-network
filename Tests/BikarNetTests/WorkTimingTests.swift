import XCTest
@testable import BikarNet

final class WorkTimingTests: XCTestCase {
    func testAnOldIdentityKeepsItsKeyWhenTheWorkGoesUp() {
        let old = Identity.generate(bits: 10)
        let new = old.meetingWork(bits: 14)
        XCTAssertEqual(new.publicKey, old.publicKey)
        XCTAssert(new.meetsWork(bits: 14))
        XCTAssertEqual(new.meetingWork(bits: 14).nonce, new.nonce, "nothing to do when it already meets it")
    }
}
