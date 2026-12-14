import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class AccountWallTests: XCTestCase {
    func testFiltersIncludeStaleExpiredAndUnsupportedAccounts() {
        let groups = SubscriptionCardGroup.group(SubscriptionCard.previewCards())
        XCTAssertEqual(groups.filter(WallFilter.attention.includes).count, 4)
        XCTAssertEqual(groups.filter(WallFilter.connected.includes).count, 5)
    }
}
