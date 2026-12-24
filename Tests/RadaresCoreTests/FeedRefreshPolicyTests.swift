// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import RadaresCore

final class FeedRefreshPolicyTests: XCTestCase {
    let policy = FeedRefreshPolicy()

    func meta(ageHours: Double) -> FeedMeta {
        FeedMeta(fetchedAt: t0.addingTimeInterval(-ageHours * 3600), featureCount: 4500)
    }

    func testManualAlwaysRefreshes() {
        XCTAssertTrue(policy.shouldRefresh(meta: meta(ageHours: 0.01), now: t0, trigger: .manual))
    }

    func testNoFeedYetRefreshesOnAnyTrigger() {
        for trigger in [FeedRefreshPolicy.Trigger.foreground, .background, .driveStart] {
            XCTAssertTrue(policy.shouldRefresh(meta: FeedMeta(), now: t0, trigger: trigger), "\(trigger)")
        }
    }

    func testForegroundAndBackgroundAtSixHours() {
        for trigger in [FeedRefreshPolicy.Trigger.foreground, .background] {
            XCTAssertFalse(policy.shouldRefresh(meta: meta(ageHours: 5.9), now: t0, trigger: trigger), "\(trigger)")
            XCTAssertTrue(policy.shouldRefresh(meta: meta(ageHours: 6), now: t0, trigger: trigger), "\(trigger)")
        }
    }

    func testDriveStartAtTwentyFourHours() {
        XCTAssertFalse(policy.shouldRefresh(meta: meta(ageHours: 23), now: t0, trigger: .driveStart))
        XCTAssertTrue(policy.shouldRefresh(meta: meta(ageHours: 25), now: t0, trigger: .driveStart))
    }

    /// A 304 says the stored body is still the published one: it counts from then, like a download.
    func testANotModifiedAnswerCountsAsCurrent() {
        var m = meta(ageHours: 30)
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0, trigger: .driveStart))
        m.checkedAt = t0.addingTimeInterval(-3600)
        XCTAssertEqual(m.currentAsOf, t0.addingTimeInterval(-3600))
        XCTAssertFalse(policy.shouldRefresh(meta: m, now: t0, trigger: .driveStart), "confirmed an hour ago")
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0.addingTimeInterval(5 * 3600), trigger: .foreground), "six hours after the check")
    }

    /// An answer about a body that is not on the phone confirms nothing.
    func testACheckWithoutAStoredFeedIsNotCurrent() {
        let m = FeedMeta(checkedAt: t0)
        XCTAssertNil(m.currentAsOf)
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0, trigger: .driveStart))
    }
}
