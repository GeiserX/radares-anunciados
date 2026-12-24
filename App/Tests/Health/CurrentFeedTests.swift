// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Which feed a launch loads when the file on disk is missing, broken or empty: old radars warn, no radars do not.

import Foundation
import RadaresCore
import XCTest
@testable import RadaresAnunciados

final class CurrentFeedTests: XCTestCase {
    private func bundled() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: FileStore.snapshotName, withExtension: "geojson")))
    }

    func testABrokenFileFallsBackToTheBackupThenTheBundle() throws {
        let good = try bundled()
        let broken = Data("{".utf8)
        let empty = Data(#"{"type":"FeatureCollection","features":[]}"#.utf8)

        let fromBackup = CurrentFeed.firstUsable { $0 == .file ? broken : good }
        XCTAssertEqual(fromBackup.found?.source, .backup)
        XCTAssertNotNil(fromBackup.errors[.file])

        let fromBundle = CurrentFeed.firstUsable { $0 == .bundle ? good : empty }
        XCTAssertEqual(fromBundle.found?.source, .bundle, "a feed with no radars is no feed")

        let locked = CurrentFeed.firstUsable { $0 == .bundle ? good : nil }
        XCTAssertEqual(locked.found?.source, .bundle)
        XCTAssertTrue(locked.errors.isEmpty, "out of reach is not broken: the file must not be replaced")

        XCTAssertNil(CurrentFeed.firstUsable { _ in nil }.found)
    }

    private func store(_ id: String) -> RadarStore {
        RadarStore(radars: [Radar(
            id: id, kind: .fixed, role: .point, start: Coordinate(latitude: 41.3, longitude: -1.9), name: id,
            source: "dgt", attribution: ""
        )])
    }

    /// The bundle's date is the age of the bundle only. A backup's is unknown, so it is asked for again at once.
    func testOnlyTheSnapshotTakesTheSnapshotsDate() throws {
        let now = Date()
        let stored = FeedMeta(etag: "e", fetchedAt: now, featureCount: 9, lastError: "broken", consecutiveFailures: 2)
        func meta(_ source: CurrentFeed.Source, copied: Bool = false, broken: Bool = false) -> FeedMeta? {
            CurrentFeed.metaAfterLoad(stored, source: source, store: store("a"), copied: copied, fileBroken: broken, snapshotDate: now)
        }
        let backup = try XCTUnwrap(meta(.backup, broken: true))
        XCTAssertNil(backup.fetchedAt)
        XCTAssertNil(backup.etag)
        XCTAssertEqual(backup.featureCount, 1)
        XCTAssertEqual(backup.consecutiveFailures, 2, "the failures are still the feed's")
        for trigger in [FeedRefreshPolicy.Trigger.foreground, .background, .driveStart] {
            XCTAssertTrue(FeedRefreshPolicy().shouldRefresh(meta: backup, now: now, trigger: trigger))
        }
        XCTAssertNil(try XCTUnwrap(meta(.backup, copied: true, broken: true)).fetchedAt)
        XCTAssertEqual(meta(.bundle, broken: true)?.fetchedAt, now)
        XCTAssertEqual(meta(.file, copied: true)?.fetchedAt, now)
        XCTAssertNil(meta(.file), "the stored meta still describes the file")
        XCTAssertNil(meta(.bundle), "out of reach is not broken")
    }

    /// A download that lands while a load writes its meta waits for it, so the download's own meta is the last one.
    func testADownloadCannotLandBetweenTheLoadAndItsMeta() {
        let feed = CurrentFeed()
        let (loaded, downloaded) = (store("loaded"), store("downloaded"))
        let done = DispatchSemaphore(value: 0)
        let installed = feed.installLoaded(loaded, provisional: false) {
            DispatchQueue.global().async {
                feed.install(downloaded)
                done.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 0.3), .timedOut, "the download got in before the meta was written")
        }
        XCTAssertTrue(installed)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(feed.store === downloaded)
        XCTAssertFalse(feed.installLoaded(loaded, provisional: false) { XCTFail("the download's meta must stay") })
        XCTAssertTrue(feed.store === downloaded)
    }
}
