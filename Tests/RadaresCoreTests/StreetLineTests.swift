// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Multipart street road lines on announced mobile radars: decoding & propagation, chunk-box candidate indexing,
// curved/parallel/perpendicular/multipart matching, per-street deduplication, sustained departure clearing,
// Madrid validity dates, pacing, cooldown, and legacy feed fallback.

import XCTest
@testable import RadaresCore

final class StreetLineTests: XCTestCase {
    private let origin = Coordinate.at(37.9838, -1.1280) // Murcia
    private static let validDay = madridDate(2026, 12, 21, 12, 0)
    private var validDay: Date { Self.validDay }

    // MARK: - Helpers

    private func buildGeoJSON(features: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "FeatureCollection", "features": features])
    }

    private func announcedFeature(
        id: String,
        at coord: Coordinate,
        name: String = "Calle Mayor",
        source: String = "murcia",
        validFrom: String = "2026-12-21",
        validTo: String = "2026-12-21",
        active: Bool = true,
        maxspeed: Int? = 50,
        street: String? = nil,
        lines: [String]? = nil
    ) -> [String: Any] {
        var props: [String: Any] = [
            "kind": "mobile_announced",
            "name": name,
            "source": source,
            "valid_from": validFrom,
            "valid_to": validTo,
            "active": active,
            "attribution": "Murcia"
        ]
        if let maxspeed { props["maxspeed"] = maxspeed }
        if let street { props["street"] = street }
        if let lines { props["lines"] = lines }
        return [
            "type": "Feature",
            "id": id,
            "geometry": ["type": "Point", "coordinates": [coord.longitude, coord.latitude]],
            "properties": props
        ]
    }

    /// Generates 1 Hz fixes following a polyline's vertices at `speed` m/s (forward or reversed).
    private func fixesAlong(
        _ polyline: Polyline,
        speed: Double = 13.8,
        reversed: Bool = false,
        startTime: Date,
        accuracy: Double = 5
    ) -> [Fix] {
        let total = polyline.length
        let steps = max(2, Int((total / speed).rounded(.up)))
        var fixes: [Fix] = []
        for i in 0...steps {
            let d = min(total, Double(i) * speed)
            let along = reversed ? (total - d) : d
            let coord = polyline.coordinate(atAlong: along)
            let nextAlong = reversed ? max(0, along - 5) : min(total, along + 5)
            let prevAlong = reversed ? min(total, along + 5) : max(0, along - 5)
            let course = Geo.bearing(
                from: polyline.coordinate(atAlong: prevAlong),
                to: polyline.coordinate(atAlong: nextAlong)
            )
            fixes.append(makeFix(coord, t: startTime.addingTimeInterval(Double(i)), speed: speed, course: course, accuracy: accuracy))
        }
        return fixes
    }

    /// A curved 600 m street bending from east (90°) to north-east (45°) to north (0°).
    private func curvedStreetPolyline() -> Polyline {
        var pts = [origin]
        let bearings: [Double] = [90, 80, 70, 60, 45, 30, 15, 0]
        for b in bearings {
            pts.append(Geo.destination(from: pts.last!, bearingDegrees: b, metres: 75))
        }
        return Polyline(vertices: pts)!
    }

    // MARK: - Feed decoding & propagation

    func testDecodesStreetAndPropagatesLinesAcrossSiblingCircles() throws {
        let part1 = Polyline(vertices: [
            origin,
            Geo.destination(from: origin, bearingDegrees: 90, metres: 300),
            Geo.destination(from: origin, bearingDegrees: 90, metres: 600)
        ])!
        let part2 = Polyline(vertices: [
            Geo.destination(from: origin, bearingDegrees: 0, metres: 40),
            Geo.destination(from: Geo.destination(from: origin, bearingDegrees: 0, metres: 40), bearingDegrees: 90, metres: 600)
        ])!
        let singleVertex = Polyline.encode([origin])
        let data = try buildGeoJSON(features: [
            announcedFeature(
                id: "murcia-calle-mayor-0",
                at: origin,
                street: "murcia-2026-12-21-calle-mayor",
                lines: [Polyline.encode(part1.vertices), "!!!invalid!!!", singleVertex, Polyline.encode(part2.vertices)]
            ),
            announcedFeature(
                id: "murcia-calle-mayor-1",
                at: Geo.destination(from: origin, bearingDegrees: 90, metres: 300),
                street: "murcia-2026-12-21-calle-mayor"
            ),
            announcedFeature(
                id: "murcia-calle-mayor-2",
                at: Geo.destination(from: origin, bearingDegrees: 90, metres: 600),
                street: "murcia-2026-12-21-calle-mayor"
            )
        ])

        let radars = try FeedDecoder.decode(data)
        XCTAssertEqual(radars.count, 3)
        for r in radars {
            XCTAssertEqual(r.kind, .mobileAnnounced)
            XCTAssertEqual(r.role, .point)
            XCTAssertFalse(r.isLine, "announced streets with streetLines are NOT stretches")
            XCTAssertEqual(r.street, "murcia-2026-12-21-calle-mayor")
            XCTAssertEqual(r.streetLines.count, 2, "invalid and 1-vertex polylines are dropped, valid parts propagated")
        }
    }

    func testRadarCodableRoundTripAndBackwardCompatibility() throws {
        let poly = curvedStreetPolyline()
        let radar = Radar(
            id: "s-0", kind: .mobileAnnounced, role: .point, start: origin,
            name: "Calle Mayor", validFrom: validDay, validTo: validDay,
            source: "murcia", attribution: "Murcia",
            street: "murcia-2026-12-21-calle-mayor",
            streetLines: [poly]
        )
        let encoded = try JSONEncoder().encode(radar)
        let decoded = try JSONDecoder().decode(Radar.self, from: encoded)
        XCTAssertEqual(decoded, radar)

        // Legacy JSON without `street` or `streetLines` must still decode cleanly.
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        dict.removeValue(forKey: "street")
        dict.removeValue(forKey: "streetLines")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacy = try JSONDecoder().decode(Radar.self, from: legacyData)
        XCTAssertNil(legacy.street)
        XCTAssertTrue(legacy.streetLines.isEmpty)
    }

    // MARK: - RadarStore chunk indexing

    func testStoreFindsStreetWhenDriverIsFarFromCircleCentre() throws {
        let farEnd = Geo.destination(from: origin, bearingDegrees: 90, metres: 1500)
        let poly = Polyline(vertices: [origin, Geo.destination(from: origin, bearingDegrees: 90, metres: 750), farEnd])!
        let dayStart = FeedDecoder.madridCalendar.startOfDay(for: validDay)
        let radar = Radar(
            id: "s-0", kind: .mobileAnnounced, role: .point, start: origin,
            name: "Avenida Larga", validFrom: dayStart, validTo: dayStart,
            source: "murcia", attribution: "Murcia",
            street: "murcia-avenida-larga", streetLines: [poly]
        )
        let store = RadarStore(radars: [radar])

        // Driver is at the far end (1500 m from circle centre `origin`), querying with 100 m radius.
        let candidates = store.candidates(near: farEnd, within: 100, on: validDay)
        XCTAssertEqual(candidates.map(\.id), ["s-0"])
        XCTAssertEqual(RadarStore.distance(from: farEnd, to: radar), 0, accuracy: 2)
    }

    // MARK: - AlertEngine scenarios

    func testCurvedStreetAlertsOncePerStreetIdNotPerCircleAndWorksBothDirections() throws {
        let curve = curvedStreetPolyline()
        let data = try buildGeoJSON(features: [
            announcedFeature(id: "c-0", at: curve.coordinate(atAlong: 100), street: "murcia-curved", lines: [Polyline.encode(curve.vertices)]),
            announcedFeature(id: "c-1", at: curve.coordinate(atAlong: 300), street: "murcia-curved"),
            announcedFeature(id: "c-2", at: curve.coordinate(atAlong: 500), street: "murcia-curved")
        ])
        let store = try RadarStore.load(geojson: data)

        // Forward direction along the curve.
        let forwardEngine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let forwardEvents = fixesAlong(curve, startTime: validDay).flatMap { forwardEngine.ingest($0) }
        let forwardWarns = forwardEvents.filter { if case .warn = $0.kind { return true }; return false }
        XCTAssertEqual(forwardWarns.count, 1, "must warn once per street ID, not once per circle")
        XCTAssertEqual(forwardWarns.first?.kind, .warn(.full))
        XCTAssertNotNil(forwardWarns.first?.phrase, "street alert must be spoken")
        XCTAssertEqual(forwardWarns.first?.radar?.street, "murcia-curved")

        // Reverse direction along the same curve (bidirectional municipal mobile radar).
        let reverseEngine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let reverseEvents = fixesAlong(curve, reversed: true, startTime: validDay).flatMap { reverseEngine.ingest($0) }
        let reverseWarns = reverseEvents.filter { if case .warn = $0.kind { return true }; return false }
        XCTAssertEqual(reverseWarns.count, 1, "bidirectional: reverse direction also warns once")
        XCTAssertEqual(reverseWarns.first?.kind, .warn(.full))
    }

    func testParallelStreet50mAwayDoesNotAlert() throws {
        let eastEnd = Geo.destination(from: origin, bearingDegrees: 90, metres: 600)
        let streetPoly = Polyline(vertices: [origin, eastEnd])!
        let data = try buildGeoJSON(features: [
            announcedFeature(id: "p-0", at: origin, street: "murcia-main", lines: [Polyline.encode(streetPoly.vertices)]),
            announcedFeature(id: "p-1", at: eastEnd, street: "murcia-main")
        ])
        let store = try RadarStore.load(geojson: data)
        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)

        // Drive parallel 50 m north of the announced street with normal 5 m GPS accuracy (limit = 25 m).
        let parallelStart = Geo.destination(from: origin, bearingDegrees: 0, metres: 50)
        let parallelEnd = Geo.destination(from: eastEnd, bearingDegrees: 0, metres: 50)
        let parallel = Polyline(vertices: [parallelStart, parallelEnd])!
        let events = fixesAlong(parallel, startTime: validDay, accuracy: 5).flatMap { engine.ingest($0) }
        let warns = events.filter { if case .warn = $0.kind { return true }; return false }
        XCTAssertTrue(warns.isEmpty, "parallel street 50 m away must not trigger a false alert")
    }

    func testPerpendicularCrossingStreetDoesNotAlert() throws {
        let eastEnd = Geo.destination(from: origin, bearingDegrees: 90, metres: 600)
        let streetPoly = Polyline(vertices: [origin, eastEnd])!
        let mid = streetPoly.coordinate(atAlong: 300)
        let data = try buildGeoJSON(features: [
            announcedFeature(id: "x-0", at: mid, street: "murcia-ew", lines: [Polyline.encode(streetPoly.vertices)])
        ])
        let store = try RadarStore.load(geojson: data)
        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)

        // Drive north-south (bearing 0°) directly across the midpoint of the east-west street.
        let south = Geo.destination(from: mid, bearingDegrees: 180, metres: 200)
        let north = Geo.destination(from: mid, bearingDegrees: 0, metres: 200)
        let crossing = Polyline(vertices: [south, north])!
        let events = fixesAlong(crossing, startTime: validDay, accuracy: 5).flatMap { engine.ingest($0) }
        let warns = events.filter { if case .warn = $0.kind { return true }; return false }
        XCTAssertTrue(warns.isEmpty, "perpendicular crossing street must not trigger a false alert")
    }

    func testMultipartStreetAlertsOnEitherPartAndClearsAfterSustainedDeparture() throws {
        // Two disjoint carriageways / branches separated by 120 m north-south.
        let branchAStart = origin
        let branchAEnd = Geo.destination(from: origin, bearingDegrees: 90, metres: 400)
        let branchA = Polyline(vertices: [branchAStart, branchAEnd])!

        let branchBStart = Geo.destination(from: origin, bearingDegrees: 0, metres: 120)
        let branchBEnd = Geo.destination(from: branchBStart, bearingDegrees: 90, metres: 400)
        let branchB = Polyline(vertices: [branchBStart, branchBEnd])!

        let data = try buildGeoJSON(features: [
            announcedFeature(
                id: "mp-0", at: branchAStart, street: "murcia-dual",
                lines: [Polyline.encode(branchA.vertices), Polyline.encode(branchB.vertices)]
            ),
            announcedFeature(id: "mp-1", at: branchBEnd, street: "murcia-dual")
        ])
        let store = try RadarStore.load(geojson: data)

        // Driving on branch B (120 m away from circle mp-0) still triggers the alert.
        let engineB = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        var t = validDay
        var events: [AlertEvent] = []
        for fix in fixesAlong(branchB, startTime: t) {
            t = fix.timestamp
            events += engineB.ingest(fix)
        }
        let warnsB = events.filter { if case .warn(.full) = $0.kind { return true }; return false }
        XCTAssertEqual(warnsB.count, 1, "must alert on branch B")

        // Leave branch B heading north (away from both parts): 3 consecutive off-street fixes emit `.passed`.
        var passedCount = 0
        for i in 1...4 {
            let away = Geo.destination(from: branchBEnd, bearingDegrees: 0, metres: Double(i) * 40)
            t = t.addingTimeInterval(1)
            let ev = engineB.ingest(makeFix(away, t: t, speed: 14, course: 0, accuracy: 5))
            passedCount += ev.filter { $0.kind == .passed }.count
        }
        XCTAssertEqual(passedCount, 1, "sustained departure from all street parts emits passed")

        // Driving on branch A also alerts in a fresh engine.
        let engineA = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let eventsA = fixesAlong(branchA, startTime: validDay).flatMap { engineA.ingest($0) }
        XCTAssertEqual(eventsA.filter { if case .warn(.full) = $0.kind { return true }; return false }.count, 1)

        // Driving in the middle between the two branches (60 m from both) must NOT alert.
        let midStart = Geo.destination(from: origin, bearingDegrees: 0, metres: 60)
        let midEnd = Geo.destination(from: midStart, bearingDegrees: 90, metres: 400)
        let between = Polyline(vertices: [midStart, midEnd])!
        let engineMid = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let eventsMid = fixesAlong(between, startTime: validDay).flatMap { engineMid.ingest($0) }
        XCTAssertTrue(eventsMid.filter { if case .warn = $0.kind { return true }; return false }.isEmpty)
    }

    func testExpiredStreetDoesNotAlert() throws {
        let poly = curvedStreetPolyline()
        let data = try buildGeoJSON(features: [
            announcedFeature(
                id: "exp-0", at: origin, validFrom: "2026-12-19", validTo: "2026-12-20", active: true,
                street: "murcia-expired", lines: [Polyline.encode(poly.vertices)]
            )
        ])
        let store = try RadarStore.load(geojson: data)
        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let events = fixesAlong(poly, startTime: validDay).flatMap { engine.ingest($0) }
        XCTAssertTrue(events.filter { if case .warn = $0.kind { return true }; return false }.isEmpty, "expired street must not alert")
    }

    func testStreetPacingAndCooldown() throws {
        let street1 = Polyline(vertices: [origin, Geo.destination(from: origin, bearingDegrees: 90, metres: 300)])!
        let s2Start = Geo.destination(from: origin, bearingDegrees: 90, metres: 350)
        let street2 = Polyline(vertices: [s2Start, Geo.destination(from: s2Start, bearingDegrees: 90, metres: 300)])!
        let data = try buildGeoJSON(features: [
            announcedFeature(id: "s1-0", at: origin, name: "Calle Uno", street: "murcia-uno", lines: [Polyline.encode(street1.vertices)]),
            announcedFeature(id: "s2-0", at: s2Start, name: "Calle Dos", street: "murcia-dos", lines: [Polyline.encode(street2.vertices)])
        ])
        let store = try RadarStore.load(geojson: data)
        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)

        // Fire street1 at t=0, then immediately hit street2 at t=2s (inside 8 s pacing gap): street2 fires visual.
        let e1 = engine.ingest(makeFix(origin, t: validDay, speed: 14, course: 90))
        XCTAssertEqual(e1.first?.kind, .warn(.full))
        let e2 = engine.ingest(makeFix(s2Start, t: validDay.addingTimeInterval(2), speed: 14, course: 90))
        XCTAssertEqual(e2.first?.kind, .warn(.visual), "inside 8 s pacing gap, second street is demoted to visual")
        XCTAssertNil(e2.first?.phrase)

        // After pacing gap (t=10s), still on street2 -> upgrades to full spoken alert.
        let e3 = engine.ingest(makeFix(street2.coordinate(atAlong: 100), t: validDay.addingTimeInterval(10), speed: 14, course: 90))
        XCTAssertEqual(e3.first?.kind, .warn(.full), "paced street alert upgrades once pacing gap ends")
        XCTAssertNotNil(e3.first?.phrase)

        // Cooldown: leave street1 and return 5 min later (< 10 min, < 2 km) -> must NOT re-fire.
        let awayPoint = Geo.destination(from: origin, bearingDegrees: 180, metres: 300)
        for i in 1...3 {
            _ = engine.ingest(makeFix(awayPoint, t: validDay.addingTimeInterval(Double(20 + i)), speed: 14, course: 180))
        }
        let earlyReturn = engine.ingest(makeFix(origin, t: validDay.addingTimeInterval(300), speed: 14, course: 90))
        XCTAssertTrue(earlyReturn.filter { if case .warn = $0.kind { return true }; return false }.isEmpty, "cooldown prevents re-firing")

        // Drive > 2 km away and wait > 10 min -> street1 fires again.
        let farAway = Geo.destination(from: origin, bearingDegrees: 180, metres: 2500)
        _ = engine.ingest(makeFix(farAway, t: validDay.addingTimeInterval(400), speed: 20, course: 180))
        let afterCooldown = engine.ingest(makeFix(origin, t: validDay.addingTimeInterval(700), speed: 14, course: 90))
        XCTAssertEqual(afterCooldown.first?.kind, .warn(.full), "fires again after 10 min and 2 km cooldown")
    }

    func testLegacyFeedWithoutStreetOrLinesStillAlertsIdentically() throws {
        let data = try buildGeoJSON(features: [
            announcedFeature(id: "legacy-0", at: origin, name: "Calle Antigua")
        ])
        let store = try RadarStore.load(geojson: data)
        let radar = try XCTUnwrap(store.radar(id: "legacy-0"))
        XCTAssertNil(radar.street)
        XCTAssertTrue(radar.streetLines.isEmpty)

        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { Self.validDay }, locale: Fixtures.es)
        let fixes = straightFixes(gate: origin, course: 90, speed: 14, metresBefore: 500, metresAfter: 100, start: validDay)
        let events = fixes.flatMap { engine.ingest($0) }
        let warns = events.filter { if case .warn(.full) = $0.kind { return true }; return false }
        XCTAssertEqual(warns.count, 1, "legacy feed without street/lines keeps existing point alert behavior")
    }
}
