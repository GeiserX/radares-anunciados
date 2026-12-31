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

    // MARK: - One street, one pass

    private func isWarn(_ e: AlertEvent) -> Bool {
        if case .warn = e.kind { return true }
        return false
    }

    private func engine(_ store: RadarStore, ledger: PassLedger = PassLedger()) -> AlertEngine {
        AlertEngine(store: store, ledger: ledger, now: { Self.validDay }, locale: Fixtures.es)
    }

    /// 600 m to the east from `origin`.
    private func eastStreet() -> Polyline {
        Polyline(vertices: [origin, Geo.destination(from: origin, bearingDegrees: 90, metres: 600)])!
    }

    /// The car is on the street already and 20 m is only the GPS offset from it: the sentence names the street.
    func testAStreetAlertNamesTheStreetAndNoDistance() throws {
        let line = eastStreet()
        let store = try RadarStore.load(geojson: buildGeoJSON(features: [
            announcedFeature(id: "n-0", at: origin, street: "murcia-mayor", lines: [Polyline.encode(line.vertices)])
        ]))
        let beside = Geo.destination(from: line.coordinate(atAlong: 300), bearingDegrees: 0, metres: 20)
        let warn = try XCTUnwrap(engine(store).ingest(makeFix(beside, t: validDay, speed: 14, course: 90)).first)
        XCTAssertEqual(warn.kind, .warn(.full))
        XCTAssertEqual(try XCTUnwrap(warn.distance), 20, accuracy: 1)
        XCTAssertEqual(warn.phrase?.spoken, "Radar móvil anunciado, Calle Mayor. Límite 50.")
        XCTAssertEqual(warn.phrase?.title, "Radar móvil anunciado · Calle Mayor")
        let en = Phrasing.make(warn, locale: Fixtures.en)
        XCTAssertEqual(en.spoken, "Announced mobile speed camera, Calle Mayor. Limit 50.")
        XCTAssertEqual(en.title, "Announced mobile speed camera · Calle Mayor")
        XCTAssertEqual(Phrasing.make(warn, locale: Fixtures.es, alsoAt: 600).spoken, "Radar móvil anunciado, Calle Mayor, y otro a 600. Límite 50.", "a camera ahead keeps its distance")
    }

    /// Two streets on the same road: the second is never "y otro a 50"; it gets its own sentence 8 s later, once.
    func testOverlappingStreetsAreSpokenOneByOne() throws {
        let line = Polyline.encode(eastStreet().vertices)
        let store = try RadarStore.load(geojson: buildGeoJSON(features: [
            announcedFeature(id: "o1-0", at: origin, name: "Calle Uno", street: "murcia-uno", lines: [line]),
            announcedFeature(id: "o2-0", at: origin, name: "Calle Dos", street: "murcia-dos", lines: [line])
        ]))
        let engine = engine(store)
        var log: [(Int, AlertEvent)] = []
        for i in 0...20 {
            let at = Geo.destination(from: origin, bearingDegrees: 90, metres: Double(i) * 14)
            log += engine.ingest(makeFix(at, t: validDay.addingTimeInterval(Double(i)), speed: 14, course: 90)).map { (i, $0) }
        }
        XCTAssertEqual(log.map(\.0), [0, 0, 8])
        XCTAssertEqual(log.map(\.1.kind), [.warn(.full), .warn(.visual), .warn(.full)])
        let spoken = log.compactMap { $0.1.phrase?.spoken }
        XCTAssertEqual(spoken.count, 2)
        XCTAssertFalse(spoken.contains { $0.contains("otro") || $0.contains("metros") }, "\(spoken)")
        XCTAssertEqual(Set(log.map { $0.1.radar?.name }), ["Calle Uno", "Calle Dos"])
        XCTAssertNotEqual(log.first?.1.radar?.name, log.last?.1.radar?.name)
    }

    /// The new feed drops the circle that stood for the street: the same pass goes on, under the same `passId`.
    func testAReplacedCircleKeepsThePassAndItsId() throws {
        let line = eastStreet()
        let radars = try RadarStore.load(geojson: buildGeoJSON(features: [
            announcedFeature(id: "r-0", at: origin, street: "murcia-mayor", lines: [Polyline.encode(line.vertices)]),
            announcedFeature(id: "r-1", at: line.vertices[1], street: "murcia-mayor")
        ])).all
        let engine = engine(RadarStore(radars: radars))
        let warn = try XCTUnwrap(engine.ingest(makeFix(origin, t: validDay, speed: 14, course: 90)).first)
        XCTAssertEqual(warn.radar?.id, "r-0")
        XCTAssertEqual(warn.radar?.passId, "street:murcia-mayor")
        XCTAssertTrue(engine.replace(store: RadarStore(radars: [radars[1]]), roads: nil).isEmpty)
        var events: [AlertEvent] = []
        for i in 1...3 {
            let away = Geo.destination(from: origin, bearingDegrees: 180, metres: Double(i) * 60)
            events += engine.ingest(makeFix(away, t: validDay.addingTimeInterval(Double(i)), speed: 14, course: 180))
        }
        XCTAssertEqual(events.map(\.kind), [.passed])
        XCTAssertEqual(events.first?.radar?.id, "r-1")
        XCTAssertEqual(events.first?.radar?.passId, warn.radar?.passId, "what the surfaces post and remove by")
    }

    /// Midnight in Madrid with the car still on the street: the notification comes down and no card says "Radar superado".
    func testAnAnnouncementThatEndsOnTheStreetClosesSilently() throws {
        let line = eastStreet()
        let store = try RadarStore.load(geojson: buildGeoJSON(features: [
            announcedFeature(id: "m-0", at: origin, street: "murcia-mayor", lines: [Polyline.encode(line.vertices)])
        ]))
        let midnight = madridDate(2026, 12, 22, 0, 0)
        let engine = AlertEngine(store: store, ledger: PassLedger(), now: { midnight }, locale: Fixtures.es)
        XCTAssertEqual(engine.ingest(makeFix(line.coordinate(atAlong: 100), t: midnight.addingTimeInterval(-1), speed: 14, course: 90)).map(\.kind), [.warn(.full)])
        let closed = engine.ingest(makeFix(line.coordinate(atAlong: 114), t: midnight, speed: 14, course: 90))
        XCTAssertEqual(closed.map(\.kind), [.passed])
        XCTAssertEqual(closed.first?.radar?.passId, "street:murcia-mayor")
        XCTAssertEqual(closed.first?.content.phase, .watching)
        XCTAssertNil(closed.first?.phrase)
        XCTAssertEqual(engine.snapshot.content.phase, .watching, "nobody drove past it")
        XCTAssertNil(engine.snapshot.next)
        XCTAssertTrue(engine.ingest(makeFix(line.coordinate(atAlong: 128), t: midnight.addingTimeInterval(1), speed: 14, course: 90)).isEmpty)
    }

    /// The first circle of a street is over (yesterday's, or inactive) and another is valid today: that one stands for it.
    func testTheStreetIsTheCircleThatCanWarnToday() throws {
        let line = Polyline.encode(eastStreet().vertices)
        for over in [
            announcedFeature(id: "d-0", at: origin, validFrom: "2026-12-20", validTo: "2026-12-20", street: "murcia-mayor", lines: [line]),
            announcedFeature(id: "d-0", at: origin, active: false, street: "murcia-mayor", lines: [line])
        ] {
            let store = try RadarStore.load(geojson: buildGeoJSON(features: [over, announcedFeature(id: "d-1", at: origin, street: "murcia-mayor")]))
            XCTAssertEqual(store.streetRadar(for: "murcia-mayor", on: validDay)?.id, "d-1")
            XCTAssertEqual(store.radar(forPassKey: "street:murcia-mayor", on: validDay)?.id, "d-1")
            XCTAssertEqual(store.streetRadar(for: "murcia-mayor", on: madridDate(2026, 12, 25))?.id, "d-0", "none valid: the first")
            XCTAssertNil(store.streetRadar(for: "murcia-otra", on: validDay))

            let engine = engine(store)
            let warns = engine.ingest(makeFix(origin, t: validDay, speed: 14, course: 90))
            XCTAssertEqual(warns.map(\.kind), [.warn(.full)])
            XCTAssertEqual(warns.first?.radar?.id, "d-1")
            XCTAssertEqual(engine.snapshot.next?.id, "d-1")
            let on = Geo.destination(from: origin, bearingDegrees: 90, metres: 14)
            XCTAssertTrue(engine.ingest(makeFix(on, t: validDay.addingTimeInterval(1), speed: 14, course: 90)).isEmpty, "the pass stays open")
        }
    }

    // MARK: - A warned radar becomes part of a street

    /// The same circle 400 m along the street, before and after the feed has the street's polyline.
    private func beforeAndAfterPolylines(circleAt metres: Double) throws -> (RadarStore, RadarStore) {
        let line = eastStreet()
        let at = line.coordinate(atAlong: metres)
        return (
            try RadarStore.load(geojson: buildGeoJSON(features: [announcedFeature(id: "g-0", at: at)])),
            try RadarStore.load(geojson: buildGeoJSON(features: [
                announcedFeature(id: "g-0", at: at, street: "murcia-mayor", lines: [Polyline.encode(line.vertices)])
            ]))
        )
    }

    func testAWarnedRadarThatGainsAStreetIsNotWarnedTwice() throws {
        let (legacy, street) = try beforeAndAfterPolylines(circleAt: 550)
        let engine = engine(legacy)
        var t = validDay
        var along = 0.0
        func drive() -> [AlertEvent] {
            along += 14
            t = t.addingTimeInterval(1)
            return engine.ingest(makeFix(Geo.destination(from: origin, bearingDegrees: 90, metres: along), t: t, speed: 14, course: 90))
        }
        var warns: [AlertEvent] = []
        while warns.isEmpty, along < 500 { warns = drive().filter(isWarn) }
        XCTAssertEqual(warns.first?.radar?.passId, "g-0")

        let closed = engine.replace(store: street, roads: nil)
        XCTAssertEqual(closed.map(\.kind), [.passed])
        XCTAssertEqual(closed.first?.radar?.passId, "g-0", "the id its notification was posted with")
        XCTAssertNil(closed.first?.phrase)
        XCTAssertNotEqual(engine.snapshot.content.phase, .passed)
        XCTAssertEqual(engine.ledger.entries.map(\.id), ["street:murcia-mayor"])
        XCTAssertNil(engine.ledger.entries.first?.passedAt, "on the street: the pass goes on")

        var later: [AlertEvent] = []
        while along < 1200 { later += drive() }
        XCTAssertEqual(later.map(\.kind), [.passed], "no second warning; one pass at the end of the street")
        XCTAssertEqual(later.first?.radar?.passId, "street:murcia-mayor")
    }

    /// Warned from the road that leads to the street: the pass closes, so three fixes short of the street are no
    /// "Radar superado", and the street does not repeat the warning.
    func testAWarnedRadarThatGainsAStreetBeforeTheCarReachesItStaysQuiet() throws {
        let (legacy, street) = try beforeAndAfterPolylines(circleAt: 0)
        let engine = engine(legacy)
        let fixes = straightFixes(gate: origin, course: 90, speed: 14, metresBefore: 500, metresAfter: 300, start: validDay)
        let fired = try XCTUnwrap(fixes.firstIndex { engine.ingest($0).contains(where: isWarn) })
        XCTAssertGreaterThan(Geo.distance(fixes[fired].coordinate, origin), 100, "still far from the street")
        XCTAssertEqual(engine.replace(store: street, roads: nil).map(\.kind), [.passed])
        XCTAssertEqual(fixes[(fired + 1)...].flatMap { engine.ingest($0) }.map(\.kind), [])
        XCTAssertEqual(engine.ledger.entries.map(\.id), ["street:murcia-mayor"])
    }

    /// The process died in between: the ledger still has the circle's id when the new feed has its street.
    func testARelaunchWithTheStreetInTheFeedIsNotWarnedTwice() throws {
        let (_, street) = try beforeAndAfterPolylines(circleAt: 300)
        let warned = PassLedger(entries: [PassLedger.Entry(id: "g-0", firedAt: validDay.addingTimeInterval(-5), level: .full)])
        let resumed = engine(street, ledger: warned)
        let first = resumed.ingest(makeFix(origin, t: validDay, speed: 14, course: 90))
        XCTAssertEqual(first.map(\.kind), [.passed])
        XCTAssertEqual(first.first?.radar?.passId, "g-0")
        XCTAssertEqual(resumed.ledger.entries.map(\.id), ["street:murcia-mayor"])
        XCTAssertTrue(resumed.ingest(makeFix(origin, t: validDay.addingTimeInterval(1), speed: 14, course: 90)).isEmpty)
    }

    /// A circle only shown so far (the pacing gap) was never heard: its street still gets its sentence.
    func testAPacedRadarThatGainsAStreetIsStillSpoken() throws {
        let (_, street) = try beforeAndAfterPolylines(circleAt: 300)
        let paced = PassLedger(entries: [PassLedger.Entry(id: "g-0", firedAt: validDay.addingTimeInterval(-5), level: .visual, paced: true)])
        let events = engine(street, ledger: paced).ingest(makeFix(origin, t: validDay, speed: 14, course: 90))
        XCTAssertEqual(events.map(\.kind), [.passed, .warn(.full)])
        XCTAssertNotNil(events.last?.phrase)
    }

    /// Several circles of one street, all warned: one entry is left, the open pass before a closed one, else the newest.
    func testTheCirclesOfAStreetLeaveOnePass() {
        func entry(_ id: String, _ seconds: Double, passed: Bool) -> PassLedger.Entry {
            PassLedger.Entry(id: id, firedAt: t0.addingTimeInterval(seconds), passedAt: passed ? t0.addingTimeInterval(seconds + 10) : nil)
        }
        func left(_ entries: [PassLedger.Entry]) -> [PassLedger.Entry] {
            var tracker = PassTracker(ledger: PassLedger(entries: entries))
            for e in entries { tracker.move(e.id, to: "street:s", closed: false, now: t0.addingTimeInterval(60)) }
            return tracker.ledger.entries
        }
        for entries in [[entry("a", 0, passed: false), entry("b", 30, passed: true)], [entry("b", 30, passed: true), entry("a", 0, passed: false)]] {
            XCTAssertEqual(left(entries).map(\.id), ["street:s"])
            XCTAssertNil(left(entries).first?.passedAt)
        }
        for entries in [[entry("a", 0, passed: true), entry("b", 30, passed: true)], [entry("b", 30, passed: true), entry("a", 0, passed: true)]] {
            XCTAssertEqual(left(entries).map(\.firedAt), [t0.addingTimeInterval(30)])
        }
    }

    // MARK: - A warned street loses its polylines

    /// A street with circles 300 m and 550 m along it, with and without its polyline, and a drive along it.
    private func streetAndItsCircles() throws -> (street: RadarStore, circles: RadarStore, fixes: [Fix]) {
        let line = eastStreet()
        func store(lines: [String]?) throws -> RadarStore {
            try RadarStore.load(geojson: buildGeoJSON(features: [
                announcedFeature(id: "l-0", at: line.coordinate(atAlong: 300), street: "murcia-mayor", lines: lines),
                announcedFeature(id: "l-1", at: line.coordinate(atAlong: 550), street: "murcia-mayor")
            ]))
        }
        return (try store(lines: [Polyline.encode(line.vertices)]), try store(lines: nil), fixesAlong(line, speed: 14, startTime: validDay))
    }

    /// The refresh keeps the circles and drops `lines`: the street's notification comes down in silence, and neither
    /// circle warns inside the cooldown.
    func testAWarnedStreetThatLosesItsLinesDoesNotWarnAgainPerCircle() throws {
        let (street, circles, fixes) = try streetAndItsCircles()
        // Positive control: on this drive the circles do warn when nothing was said before.
        let fresh = engine(circles)
        XCTAssertFalse(fixes.flatMap { fresh.ingest($0) }.filter(isWarn).isEmpty)

        let engine = engine(street)
        XCTAssertEqual(engine.ingest(fixes[0]).map(\.kind), [.warn(.full)])
        let closed = engine.replace(store: circles, roads: nil)
        XCTAssertEqual(closed.map(\.kind), [.passed])
        XCTAssertEqual(closed.first?.radar?.passId, "street:murcia-mayor", "the id its notification was posted with")
        XCTAssertNil(closed.first?.phrase)
        XCTAssertEqual(closed.first?.content.phase, .watching, "no \"Radar superado\"")
        XCTAssertNotEqual(engine.snapshot.content.phase, .passed)
        XCTAssertEqual(Set(engine.ledger.entries.map(\.id)), ["l-0", "l-1"])
        XCTAssertTrue(engine.ledger.entries.allSatisfy { $0.passedAt != nil && $0.firedAt == validDay }, "closed, the cooldown runs from the warning")

        XCTAssertEqual(fixes.dropFirst().flatMap { engine.ingest($0) }.map(\.kind), [], "no second warning, no pass")

        // The polylines come back: still one warning.
        XCTAssertTrue(engine.replace(store: street, roads: nil).isEmpty)
        XCTAssertEqual(engine.ledger.entries.map(\.id), ["street:murcia-mayor"])
        let back = makeFix(origin, t: fixes.last!.timestamp.addingTimeInterval(60), speed: 14, course: 90)
        XCTAssertTrue(engine.ingest(back).isEmpty)
    }

    /// The street was already passed when the refresh came: nothing to take down, the cooldown still holds.
    func testAPassedStreetThatLosesItsLinesKeepsItsCooldown() throws {
        let (street, circles, fixes) = try streetAndItsCircles()
        let passedAt = validDay.addingTimeInterval(-60)
        let passed = PassLedger(entries: [PassLedger.Entry(id: "street:murcia-mayor", firedAt: validDay.addingTimeInterval(-90), passedAt: passedAt)])
        let engine = engine(street, ledger: passed)
        XCTAssertTrue(engine.replace(store: circles, roads: nil).isEmpty)
        XCTAssertEqual(engine.ledger.entries.map(\.passedAt), [passedAt, passedAt])
        XCTAssertEqual(fixes.flatMap { engine.ingest($0) }.map(\.kind), [])
    }

    /// A street only shown so far (the pacing gap) was never heard: its circles still get their sentence.
    func testAPacedStreetThatLosesItsLinesIsStillSpoken() throws {
        let (street, circles, fixes) = try streetAndItsCircles()
        let paced = PassLedger(entries: [PassLedger.Entry(id: "street:murcia-mayor", firedAt: validDay.addingTimeInterval(-5), level: .visual, paced: true)])
        let engine = engine(street, ledger: paced)
        XCTAssertEqual(engine.replace(store: circles, roads: nil).map(\.kind), [.passed])
        XCTAssertTrue(fixes.flatMap { engine.ingest($0) }.contains { isWarn($0) && $0.phrase != nil })
    }

    // MARK: - A mid-road join restored after a relaunch

    /// Joined 1 km past the gate, relaunched 80 s and 2 km later: 90 km/h, not the 180 of counting the way from the
    /// gate twice. Entered 500 m before the gate, those 500 m still count.
    func testTheAverageAfterARelaunchCountsOnlyTheRoadDriven() throws {
        let start = origin
        let bend = Geo.destination(from: start, bearingDegrees: 90, metres: 2500)
        let end = Geo.destination(from: bend, bearingDegrees: 60, metres: 2500)
        let line = Polyline(vertices: [start, bend, end])!
        let radar = makeRadar(id: "avg", kind: .stretch, role: .averageSpeedSection, start: start, end: end, bidirectional: true)
        let roads = RoadGeometry(shapes: ["avg": .line(line, gatesStart: [], gatesEnd: [])])

        func average(forward: Bool, entry: Coordinate) -> Double? {
            let state = DriveSnapshot.StretchState(
                radar: radar, enteredAt: t0, entryGate: forward ? start : end, remainingMetres: 4000, entrySpeedMps: 25, entryCoordinate: entry
            )
            var tracker = StretchTracker(resuming: state)
            let along = forward ? 3000 : line.length - 3000
            let segment = line.project(line.coordinate(atAlong: along)).segmentBearing
            let course = forward ? segment : Geo.normalize(segment + 180)
            let fix = makeFix(line.coordinate(atAlong: along), t: t0.addingTimeInterval(80), speed: 25, course: course)
            XCTAssertNil(tracker.ingest(fix, courseDegrees: course, warnDistance: 625, speedMps: 25, candidates: [], roads: roads, now: fix.timestamp))
            return tracker.inside?.avgKmh
        }

        XCTAssertEqual(try XCTUnwrap(average(forward: true, entry: line.coordinate(atAlong: 1000))), 90, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(average(forward: false, entry: line.coordinate(atAlong: line.length - 1000))), 90, accuracy: 1)
        let before = Geo.destination(from: start, bearingDegrees: 270, metres: 500)
        XCTAssertEqual(try XCTUnwrap(average(forward: true, entry: before)), 3500 / 80 * 3.6, accuracy: 1)
        let beyond = Geo.destination(from: end, bearingDegrees: 60, metres: 500)
        XCTAssertEqual(try XCTUnwrap(average(forward: false, entry: beyond)), 3500 / 80 * 3.6, accuracy: 1)
    }
}
