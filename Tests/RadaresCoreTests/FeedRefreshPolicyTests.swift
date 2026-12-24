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
        m.confirm(at: t0.addingTimeInterval(-3600))
        XCTAssertEqual(m.currentAsOf, t0.addingTimeInterval(-3600))
        XCTAssertFalse(policy.shouldRefresh(meta: m, now: t0, trigger: .driveStart), "confirmed an hour ago")
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0.addingTimeInterval(5 * 3600), trigger: .foreground), "six hours after the check")
    }

    /// Older versions moved `checkedAt` on a failed attempt too. Their stored value has no marker and confirms nothing.
    func testACheckStoredByAnOlderVersionIsNotAConfirmation() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let (fetched, checked) = (t0.addingTimeInterval(-8 * 86_400), t0.addingTimeInterval(-3600))
        let json = """
            {"fetchedAt":\(fetched.timeIntervalSince1970),"checkedAt":\(checked.timeIntervalSince1970),\
            "featureCount":4500,"countsByKind":[],"consecutiveFailures":1}
            """
        var m = try decoder.decode(FeedMeta.self, from: Data(json.utf8))
        XCTAssertEqual(m.checkedAt, checked)
        XCTAssertEqual(m.currentAsOf, fetched)
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0, trigger: .foreground))

        m.confirm(at: t0)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let stored = try decoder.decode(FeedMeta.self, from: encoder.encode(m))
        XCTAssertEqual(stored.currentAsOf, t0, "the marker survives the file")
    }

    /// An answer about a body that is not on the phone confirms nothing.
    func testACheckWithoutAStoredFeedIsNotCurrent() {
        var m = FeedMeta()
        m.confirm(at: t0)
        XCTAssertNil(m.currentAsOf)
        XCTAssertTrue(policy.shouldRefresh(meta: m, now: t0, trigger: .driveStart))
    }
}
