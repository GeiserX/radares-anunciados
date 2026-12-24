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
}
