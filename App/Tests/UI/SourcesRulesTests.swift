// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Honest active vs historical counts on the Fuentes screen: municipal mobile_announced sources show how many radars are
// active today, and when 0 are active they show the last valid date instead of presenting historical totals as active.

import RadaresCore
import XCTest
@testable import RadaresAnunciados

final class SourcesRulesTests: XCTestCase {
    private let madrid = FeedDecoder.madridCalendar
    private var today: Date { madrid.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 12))! }

    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        madrid.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func announced(_ id: String, source: String, from: Date, to: Date, active: Bool = true) -> Radar {
        Radar(
            id: id, kind: .mobileAnnounced, role: .point,
            start: Coordinate(latitude: 37.9922, longitude: -1.1307),
            name: id, validFrom: from, validTo: to, active: active,
            source: source, attribution: "Ayuntamiento de \(source)"
        )
    }

    private func fixed(_ id: String, source: String) -> Radar {
        Radar(
            id: id, kind: .fixed, role: .point,
            start: Coordinate(latitude: 40.4168, longitude: -3.7038),
            name: id, source: source, attribution: "DGT (CC BY 4.0)"
        )
    }

    func testAllExpiredMunicipalSourceShowsZeroActiveAndLastValidDate() throws {
        let radars = [
            announced("m1", source: "murcia", from: day(2026, 12, 1), to: day(2026, 12, 20), active: false),
            announced("m2", source: "murcia", from: day(2026, 12, 21), to: day(2026, 12, 27), active: true),
            announced("m3", source: "murcia", from: day(2026, 12, 15), to: day(2026, 12, 22), active: false),
        ]

        let rows = SourcesRules.rows(from: radars, on: today)
        let murcia = try XCTUnwrap(rows.first)
        XCTAssertEqual(murcia.id, "murcia")
        XCTAssertEqual(murcia.totalCount, 3)
        XCTAssertEqual(murcia.activeCount, 0)
        XCTAssertTrue(murcia.hasMobileAnnounced)
        XCTAssertEqual(murcia.lastValidTo, day(2026, 12, 27))

        let es = try XCTUnwrap(murcia.statusLabel(locale: Locale(identifier: "es_ES")))
        XCTAssertTrue(es.hasPrefix("0 activos hoy · último hasta "), "unexpected Spanish label: \(es)")
        XCTAssertTrue(es.contains("27"), "expected day 27 in \(es)")
        XCTAssertTrue(es.lowercased().contains("dic"), "expected dic in \(es)")

        let en = try XCTUnwrap(murcia.statusLabel(locale: Locale(identifier: "en_US")))
        XCTAssertTrue(en.hasPrefix("0 active today · last until "), "unexpected English label: \(en)")
        XCTAssertTrue(en.contains("27"), "expected day 27 in \(en)")
        XCTAssertTrue(en.lowercased().contains("dec"), "expected Dec in \(en)")
    }

    func testActiveMunicipalSourceCountsOnlyTodayAndPermanentSourceSortsAboveExpired() throws {
        let radars = [
            announced("m1", source: "murcia", from: day(2026, 12, 20), to: day(2026, 12, 27)),
            announced("m2", source: "murcia", from: day(2026, 12, 20), to: day(2026, 12, 27)),
            announced("m3", source: "murcia", from: day(2026, 12, 20), to: day(2026, 12, 27)),
            announced("l1", source: "leon", from: day(2026, 12, 29), to: day(2027, 1, 2)),
            announced("l2", source: "leon", from: day(2026, 12, 10), to: day(2026, 12, 15)),
            fixed("d1", source: "dgt"),
            fixed("d2", source: "dgt"),
        ]

        let rows = SourcesRules.rows(from: radars, on: today)
        XCTAssertEqual(rows.map(\.id), ["dgt", "leon", "murcia"])

        let dgt = try XCTUnwrap(rows.first { $0.id == "dgt" })
        XCTAssertEqual(dgt.activeCount, 2)
        XCTAssertFalse(dgt.hasMobileAnnounced)
        XCTAssertNil(dgt.statusLabel(locale: Locale(identifier: "es_ES")))

        let leon = try XCTUnwrap(rows.first { $0.id == "leon" })
        XCTAssertEqual(leon.totalCount, 2)
        XCTAssertEqual(leon.activeCount, 1)
        XCTAssertTrue(leon.hasMobileAnnounced)
        XCTAssertNil(leon.statusLabel(locale: Locale(identifier: "es_ES")))

        let murcia = try XCTUnwrap(rows.first { $0.id == "murcia" })
        XCTAssertEqual(murcia.totalCount, 3)
        XCTAssertEqual(murcia.activeCount, 0)
        XCTAssertNotNil(murcia.statusLabel(locale: Locale(identifier: "es_ES")))
    }
}
