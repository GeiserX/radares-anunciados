// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The map's pure rules (design 4.4): only radars that can warn today (and grey reports), a corridor longer than the
// box still drawn when the car is in its middle, and the road drawn under a stretch when the sidecar has one.

import RadaresCore
import XCTest
@testable import RadaresAnunciados

final class MapRulesTests: XCTestCase {
    /// León city centre.
    private let leon = Coordinate(latitude: 42.5987, longitude: -5.5671)
    private let today = FeedDecoder.madridCalendar.date(from: DateComponents(year: 2026, month: 10, day: 23, hour: 12))!

    private func day(_ offset: Int) -> Date {
        FeedDecoder.madridCalendar.startOfDay(for: today).addingTimeInterval(Double(offset) * 86_400)
    }

    private func announced(from: Int, to: Int, active: Bool) -> Radar {
        Radar(
            id: "leon-announced", kind: .mobileAnnounced, role: .point,
            start: Geo.destination(from: leon, bearingDegrees: 45, metres: 800),
            name: "Avenida de Europa", validFrom: day(from), validTo: day(to), active: active,
            source: "leon", attribution: ""
        )
    }

    private func stretch(_ id: String, from: Coordinate, to: Coordinate, role: Role = .mobileCorridor, source: String = "dgt_invive") -> Radar {
        Radar(
            id: id, kind: .stretch, role: role, start: from, end: to,
            chordMetres: Geo.distance(from, to), name: id, source: source, attribution: ""
        )
    }

    private func ids(_ radars: [Radar], roadLine: (String) -> [Coordinate]? = { _ in nil }) -> [String] {
        MapRules.nearby(store: RadarStore(radars: radars), centre: leon, on: today, roadLine: roadLine).map(\.id)
    }

    /// An announced radar whose days are over (the feed marks it active=false) is not drawn; the same radar announced
    /// for today is. A grey report stays.
    func testAnExpiredAnnouncedRadarIsNotDrawn() {
        XCTAssertEqual(ids([announced(from: -10, to: -3, active: false)]), [], "expired and inactive: stale marker")
        XCTAssertEqual(ids([announced(from: -10, to: -3, active: true)]), [], "past dates alone already hide it")
        XCTAssertEqual(ids([announced(from: 0, to: 2, active: true)]), ["leon-announced"], "announced for today: drawn")
        let report = Radar(
            id: "note", kind: .reported, role: .point, start: leon, name: "nota", active: false, source: "osm", attribution: ""
        )
        XCTAssertEqual(ids([report]), ["note"], "an unconfirmed report is drawn in grey")
    }

    /// A 12 km corridor with snapped road geometry centred on the map: both ends 6 km away, outside the 5 km box, yet
    /// the road crosses it. A corridor 30 km away is not drawn.
    func testACorridorCrossingTheBoxIsDrawnWithBothEndsOutside() {
        let through = stretch(
            "through",
            from: Geo.destination(from: leon, bearingDegrees: 0, metres: 6000),
            to: Geo.destination(from: leon, bearingDegrees: 180, metres: 6000)
        )
        let farCentre = Geo.destination(from: leon, bearingDegrees: 90, metres: 30_000)
        let far = stretch(
            "far",
            from: Geo.destination(from: farCentre, bearingDegrees: 0, metres: 6000),
            to: Geo.destination(from: farCentre, bearingDegrees: 180, metres: 6000)
        )
        let throughRoad = [through.start, leon, through.end!]
        let farRoad = [far.start, farCentre, far.end!]
        let roadFor: (String) -> [Coordinate]? = { id in
            switch id {
            case "through": throughRoad
            case "far": farRoad
            default: nil
            }
        }
        XCTAssertEqual(ids([through, far], roadLine: roadFor), ["through"])
        let item = MapRules.nearby(store: RadarStore(radars: [through]), centre: leon, on: today, roadLine: roadFor).first
        XCTAssertEqual(item?.lines, [throughRoad])
    }

    /// A stretch without road geometry in `roads.json` emits no 2-point straight crow-flies chord: when `start` is in
    /// the box, only the marker is shown (`line == nil`); when `start` is outside, nothing is drawn.
    func testAStretchWithoutRoadGeometryEmitsNoStraightChord() throws {
        let unmatched = stretch(
            "n332",
            from: leon,
            to: Geo.destination(from: leon, bearingDegrees: 180, metres: 25_000)
        )
        let items = MapRules.nearby(store: RadarStore(radars: [unmatched]), centre: leon, on: today) { _ in nil }
        let item = try XCTUnwrap(items.first, "marker at start inside box is still shown")
        XCTAssertTrue(item.lines.isEmpty, "must never draw a 2-point straight crow-flies chord")
        XCTAssertNil(item.lineStyle)
        XCTAssertEqual(item.markerCoordinate, unmatched.start)

        let outside = stretch(
            "outside",
            from: Geo.destination(from: leon, bearingDegrees: 0, metres: 8_000),
            to: Geo.destination(from: leon, bearingDegrees: 180, metres: 8_000)
        )
        XCTAssertEqual(ids([outside]), [], "an unmatched stretch whose start is outside the box emits no chord")
    }

    /// A `mobileCorridor` with road geometry places its marker at the polyline midpoint and uses translucent dashed
    /// corridor styling distinct from solid `averageSpeedSection` styling and short-dashed announced streets.
    func testCorridorMidpointMarkerAndDistinctLineStyles() throws {
        let start = Geo.destination(from: leon, bearingDegrees: 270, metres: 4_000)
        let end = Geo.destination(from: leon, bearingDegrees: 90, metres: 4_000)
        let road = [start, leon, end]

        let corridor = stretch("corridor", from: start, to: end, role: .mobileCorridor, source: "dgt_invive")
        let section = stretch("section", from: start, to: end, role: .averageSpeedSection, source: "dgt")
        let items = MapRules.nearby(store: RadarStore(radars: [corridor, section]), centre: leon, on: today) { _ in road }

        let corridorItem = try XCTUnwrap(items.first { $0.id == "corridor" })
        let sectionItem = try XCTUnwrap(items.first { $0.id == "section" })

        XCTAssertEqual(Geo.distance(corridorItem.markerCoordinate, leon), 0, accuracy: 5, "corridor marker sits at midpoint")
        XCTAssertGreaterThan(Geo.distance(corridorItem.markerCoordinate, start), 3_500)
        XCTAssertEqual(sectionItem.markerCoordinate, start, "average-speed section marker stays at start")

        XCTAssertEqual(corridorItem.lineStyle, .mobileCorridor)
        XCTAssertEqual(sectionItem.lineStyle, .averageSpeedSection)
        XCTAssertNotEqual(corridorItem.lineStyle, sectionItem.lineStyle)
        XCTAssertEqual(corridorItem.lineStyle?.lineWidth, 2.5)
        XCTAssertEqual(corridorItem.lineStyle?.opacity, 0.45)
        XCTAssertEqual(corridorItem.lineStyle?.dash, [8, 6])
        XCTAssertEqual(sectionItem.lineStyle?.lineWidth, 3.5)
        XCTAssertEqual(sectionItem.lineStyle?.opacity, 0.85)
        XCTAssertEqual(sectionItem.lineStyle?.dash, [])
        XCTAssertEqual(sectionItem.lineStyle?.haloLineWidth, 5.5)
        XCTAssertEqual(sectionItem.lineStyle?.haloOpacity, 0.67)
        XCTAssertNotNil(sectionItem.lineStyle?.haloStrokeStyle)
        XCTAssertEqual(sectionItem.endCapCoordinate, end, "average-speed section places end-cap dot at final road coordinate")

        XCTAssertNil(corridorItem.lineStyle?.haloLineWidth)
        XCTAssertNil(corridorItem.lineStyle?.haloOpacity)
        XCTAssertNil(corridorItem.lineStyle?.haloStrokeStyle)
        XCTAssertNil(corridorItem.endCapCoordinate, "mobile corridor must not get an end-cap dot")

        let streetItems = MapRules.nearby(
            store: RadarStore(radars: [streetPoint("s1", metres: 0), streetPoint("s2", metres: 400)]),
            centre: leon,
            on: today
        )
        let streetItem = try XCTUnwrap(streetItems.first)
        XCTAssertEqual(streetItem.lineStyle, .street)
        XCTAssertEqual(streetItem.lineStyle?.lineWidth, 2.5)
        XCTAssertEqual(streetItem.lineStyle?.opacity, 0.45)
        XCTAssertEqual(streetItem.lineStyle?.dash, [4, 4])
        XCTAssertNil(streetItem.lineStyle?.haloLineWidth)
        XCTAssertNil(streetItem.lineStyle?.haloStrokeStyle)
        XCTAssertNil(streetItem.endCapCoordinate, "announced street must not get an end-cap dot")

        let unmatchedSection = MapRules.nearby(
            store: RadarStore(radars: [stretch("section-no-road", from: leon, to: end, role: .averageSpeedSection, source: "dgt")]),
            centre: leon,
            on: today
        ) { _ in nil }
        let unmatchedSectionItem = try XCTUnwrap(unmatchedSection.first)
        XCTAssertTrue(unmatchedSectionItem.lines.isEmpty)
        XCTAssertNil(unmatchedSectionItem.endCapCoordinate, "average-speed section without road geometry has no end-cap dot")
    }

    /// A stretch with a road line draws the road, not the chord; a bowed road that comes into the box while the
    /// chord stays outside keeps the stretch on the map. Points never get a line.
    func testALineWithARoadDrawsTheRoad() throws {
        let start = Geo.destination(from: leon, bearingDegrees: 270, metres: 12_000)
        let end = Geo.destination(from: leon, bearingDegrees: 90, metres: 12_000)
        let bowedChord = stretch("bowed", from: Geo.destination(from: start, bearingDegrees: 0, metres: 9000), to: Geo.destination(from: end, bearingDegrees: 0, metres: 9000))
        let road = [bowedChord.start, leon, bowedChord.end!]
        XCTAssertEqual(ids([bowedChord]), [], "the chord 9 km north misses the box")
        let items = MapRules.nearby(store: RadarStore(radars: [bowedChord]), centre: leon, on: today) { $0 == "bowed" ? road : nil }
        let item = try XCTUnwrap(items.first, "the road through the centre keeps it")
        XCTAssertEqual(item.lines, [road])

        let point = Radar(id: "p", kind: .fixed, role: .point, start: leon, name: "p", source: "dgt", attribution: "")
        let pointItem = try XCTUnwrap(
            MapRules.nearby(store: RadarStore(radars: [point]), centre: leon, on: today) { _ in road }.first,
            "a point at the centre is drawn"
        )
        XCTAssertTrue(pointItem.lines.isEmpty, "a point never gets a line, even when a road is supplied")
    }

    func testTheRegionOnScreenDecidesTheRadiusWithinItsLimits() {
        XCTAssertEqual(MapRules.Query(centre: leon, latitudeSpan: 0.001, longitudeSpan: 0.001).radius, Thresholds.mapRadiusM)
        XCTAssertEqual(MapRules.Query(centre: leon, latitudeSpan: 0.2, longitudeSpan: 0.1).radius, 11_132, accuracy: 10)
        XCTAssertEqual(MapRules.Query(centre: leon, latitudeSpan: 8, longitudeSpan: 8).radius, MapRules.Query.maxRadius)
    }

    /// The scan runs again when the screen leaves what was drawn, not on every tick.
    func testWhatWasDrawnCoversASmallMoveAndNotALargeOne() {
        let drawn = MapRules.Query(centre: leon, radius: 10_000)
        func moved(_ metres: Double, radius: Double = 10_000) -> MapRules.Query {
            MapRules.Query(centre: Geo.destination(from: leon, bearingDegrees: 0, metres: metres), radius: radius)
        }
        XCTAssertTrue(drawn.covers(moved(0)))
        XCTAssertTrue(drawn.covers(moved(4_000)))
        XCTAssertFalse(drawn.covers(moved(6_000)))
        XCTAssertFalse(drawn.covers(moved(0, radius: 20_000)), "zoomed out")
        XCTAssertFalse(MapRules.Query(centre: leon, radius: 30_000).covers(moved(0, radius: 6_000)), "zoomed far in")
    }

    /// What makes a parked map ask again: another feed, another sidecar (a new generation, the same store), another day.
    func testTheListsAreAskedForAgainWhenTheFeedOrTheMadridDayChanges() {
        let store = RadarStore(radars: [])
        // 23:30 in Madrid on 23 October: an hour later it is another day there, and still the 23rd in UTC.
        let evening = day(0).addingTimeInterval(23.5 * 3600)
        let inputs = MapRules.Inputs(store: store, generation: 1, now: evening)
        XCTAssertEqual(inputs, MapRules.Inputs(store: store, generation: 1, now: evening.addingTimeInterval(60)))
        XCTAssertNotEqual(inputs, MapRules.Inputs(store: store, generation: 2, now: evening), "a new road sidecar")
        XCTAssertNotEqual(inputs, MapRules.Inputs(store: RadarStore(radars: []), generation: 1, now: evening), "a new feed")
        XCTAssertNotEqual(inputs, MapRules.Inputs(store: store, generation: 1, now: evening.addingTimeInterval(3600)), "past midnight in Madrid")
    }

    func testTheCardFallsBackToTheNearestRadarDuringADrive() {
        let near = Radar(id: "near", kind: .fixed, role: .point, start: leon, name: "near", source: "dgt", attribution: "")
        let next = Radar(id: "next", kind: .fixed, role: .point, start: leon, name: "next", source: "dgt", attribution: "")
        let idle = MapRules.Nearest(radar: near, metres: 3000)
        var snapshot = DriveSnapshot.empty(at: today)
        XCTAssertEqual(MapRules.nearest(snapshot: nil, idle: idle), idle)
        XCTAssertEqual(MapRules.nearest(snapshot: snapshot, idle: idle), idle, "nothing within the engine's reach")
        snapshot.next = next
        XCTAssertEqual(MapRules.nearest(snapshot: snapshot, idle: idle), idle, "no distance to show")
        snapshot.distanceMetres = 800
        XCTAssertEqual(MapRules.nearest(snapshot: snapshot, idle: idle), MapRules.Nearest(radar: next, metres: 800))
        XCTAssertNil(MapRules.nearest(snapshot: .empty(at: today), idle: nil))
    }

    func testTheScreenStaysOnDuringADriveAndAShortStop() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertTrue(MapRules.keepsScreenAwake(.driving, now: now))
        XCTAssertTrue(MapRules.keepsScreenAwake(.paused(since: now.addingTimeInterval(-60)), now: now))
        XCTAssertFalse(MapRules.keepsScreenAwake(.paused(since: now.addingTimeInterval(-600)), now: now), "parked")
        XCTAssertFalse(MapRules.keepsScreenAwake(.idle, now: now))
        XCTAssertFalse(MapRules.keepsScreenAwake(.probing, now: now))
    }

    func testTheCardTellsADriveFromAPreview() {
        XCTAssertEqual(MapRules.status(state: .idle, warningsOff: false), .idle)
        XCTAssertEqual(MapRules.status(state: .idle, warningsOff: true), .off)
        XCTAssertEqual(MapRules.status(state: .driving, warningsOff: true), .driving, "a test drive warns with the switch off")
        XCTAssertEqual(MapRules.status(state: .paused(since: today), warningsOff: false), .paused)
    }

    /// Parked or still finding out, the card is the radar alone; only a drive, its pause or no warnings at all get a line.
    func testTheCardSaysNothingAboutADriveThatIsNotOn() {
        XCTAssertEqual(MapRules.status(state: .probing, warningsOff: false), .probing)
        XCTAssertNil(MapRules.Status.idle.header)
        XCTAssertNil(MapRules.Status.probing.header)
        XCTAssertEqual(MapRules.Status.driving.header?.label, "En viaje · avisos activos")
        XCTAssertEqual(MapRules.Status.paused.header?.label, "Viaje en pausa")
        XCTAssertEqual(MapRules.Status.off.header?.label, "Sin avisos ahora")
        XCTAssertEqual(MapRules.Status.idle.emptyNote, "Sin radares cerca")
        XCTAssertEqual(MapRules.Status.probing.emptyNote, "Sin radares cerca")
        XCTAssertEqual(MapRules.Status.driving.emptyNote, "Sin radares por delante")
    }

    func testOnlyWhatStopsTheWarningsShowsOnTheMap() {
        XCTAssertTrue(MapRules.showsProblem(overall: .fail, warningsOff: false))
        XCTAssertTrue(MapRules.showsProblem(overall: .warn, warningsOff: true), "paused until tomorrow")
        XCTAssertFalse(MapRules.showsProblem(overall: .warn, warningsOff: false), "a row to review stays in Estado")
        XCTAssertFalse(MapRules.showsProblem(overall: .ok, warningsOff: false))
        XCTAssertFalse(MapRules.showsProblem(overall: nil, warningsOff: false), "no report yet")
    }

    func testLeavingWithTheMapOpenProbesAgain() {
        XCTAssertTrue(MapRules.shouldProbe(state: .idle, speed: 5, age: 1))
        XCTAssertFalse(MapRules.shouldProbe(state: .idle, speed: 1.4, age: 1), "walking")
        XCTAssertFalse(MapRules.shouldProbe(state: .idle, speed: -1, age: 1), "no speed")
        XCTAssertFalse(MapRules.shouldProbe(state: .idle, speed: 5, age: 60), "an old position")
        XCTAssertFalse(MapRules.shouldProbe(state: .probing, speed: 5, age: 1))
    }

    @MainActor
    func testTheAppOpensOnTheMapAndTheIntroductionEndsThere() {
        let model = AppModel.shared
        let (done, tab, onboarding) = (UserDefaults.standard.object(forKey: SettingsKey.onboardingDone), model.selectedTab, model.showOnboarding)
        defer {
            UserDefaults.standard.set(done, forKey: SettingsKey.onboardingDone)
            (model.selectedTab, model.showOnboarding) = (tab, onboarding)
        }
        XCTAssertEqual(tab, .mapa)
        model.selectedTab = .estado
        model.finishOnboarding()
        XCTAssertEqual(model.selectedTab, .mapa)
        XCTAssertFalse(model.showOnboarding)
    }

    // MARK: Announced streets

    private func streetPoint(_ id: String, metres: Double, name: String = "Calle Mayor", source: String = "leon", from: Int = 0) -> Radar {
        Radar(
            id: id, kind: .mobileAnnounced, role: .point, start: Geo.destination(from: leon, bearingDegrees: 90, metres: metres),
            name: name, validFrom: day(from), validTo: day(2), source: source, attribution: ""
        )
    }

    /// Four points of a 1.2 km street: one marker in the middle, a line from one end to the other, whatever the order of
    /// the feed. The store keeps the four, so the alerts do too.
    func testAnAnnouncedStreetIsOneMarkerWithALine() throws {
        let points = [streetPoint("c", metres: 800), streetPoint("a", metres: 0), streetPoint("d", metres: 1200), streetPoint("b", metres: 500)]
        let store = RadarStore(radars: points)
        let items = MapRules.nearby(store: store, centre: leon, on: today)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(["b", "c"].contains(item.id), "the middle, not an end: \(item.id)")
        XCTAssertTrue(item.isStreet)
        let line = try XCTUnwrap(item.lines.first)
        XCTAssertEqual(item.lines.count, 1)
        let ends = ["a", "b", "c", "d"].map { id in points.first { $0.id == id }!.start }
        XCTAssertTrue(line == ends || line == ends.reversed(), "from one end to the other")
        XCTAssertEqual(store.all.count, 4)
        XCTAssertEqual(store.candidates(near: leon, within: Thresholds.mapRadiusM, on: today).count, 4, "the alerts keep every point")
    }

    func testPointsOfTheSameNameFarApartAreTwoStreets() {
        let far = Thresholds.announcedStreetLinkM + 100
        let points = [
            streetPoint("a1", metres: 0), streetPoint("a2", metres: 300),
            streetPoint("b1", metres: 300 + far), streetPoint("b2", metres: 600 + far), streetPoint("alone", metres: 600 + far * 2),
        ]
        let items = MapRules.nearby(store: RadarStore(radars: points), centre: leon, on: today)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.filter(\.isStreet).count, 2)
        XCTAssertTrue(items.first { $0.id == "alone" }?.lines.isEmpty ?? false)
    }

    /// Multipart street with real `streetLines`: draws separate polylines without connecting them, groups all circles
    /// by `street` ID, places the single marker at the arc-length midpoint of the longest road part, and checks
    /// viewport visibility against every part.
    func testMultipartStreetDrawsSeparatePolylinesAndPlacesMarkerOnLongestPart() throws {
        let shortPart = Polyline(vertices: [
            leon,
            Geo.destination(from: leon, bearingDegrees: 90, metres: 300)
        ])!
        let longStart = Geo.destination(from: leon, bearingDegrees: 0, metres: 100)
        let longEnd = Geo.destination(from: longStart, bearingDegrees: 90, metres: 1_200)
        let longPart = Polyline(vertices: [longStart, Geo.destination(from: longStart, bearingDegrees: 90, metres: 600), longEnd])!
        let expectedMid = longPart.coordinate(atAlong: longPart.length / 2)

        let r0 = Radar(
            id: "ms-0", kind: .mobileAnnounced, role: .point, start: leon,
            name: "Avenida Doble", validFrom: day(0), validTo: day(2), source: "murcia", attribution: "",
            street: "murcia-avenida-doble", streetLines: [shortPart, longPart]
        )
        let r1 = Radar(
            id: "ms-1", kind: .mobileAnnounced, role: .point, start: longEnd,
            name: "Avenida Doble", validFrom: day(0), validTo: day(2), source: "murcia", attribution: "",
            street: "murcia-avenida-doble", streetLines: [shortPart, longPart]
        )

        let items = MapRules.nearby(store: RadarStore(radars: [r0, r1]), centre: leon, on: today)
        XCTAssertEqual(items.count, 1, "all circles of one street collapse to one item")
        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isStreet)
        XCTAssertEqual(item.lineStyle, .street)
        XCTAssertEqual(item.lines, [shortPart.vertices, longPart.vertices], "parts stay separate, never connected")
        XCTAssertEqual(Geo.distance(item.markerCoordinate, expectedMid), 0, accuracy: 2, "marker sits at midpoint of longest part")

        // Single-circle street with streetLines still renders its road line.
        let singleItems = MapRules.nearby(store: RadarStore(radars: [r0]), centre: leon, on: today)
        XCTAssertEqual(singleItems.count, 1)
        XCTAssertEqual(singleItems.first?.lines.count, 2)

        // Viewport visibility: centre the box 5.3 km east of `longEnd`? Put `shortPart` inside and `longPart` midpoint outside.
        let farCentre = Geo.destination(from: longEnd, bearingDegrees: 90, metres: 4_800)
        // `expectedMid` is 600 m west of `longEnd` -> 5,400 m west of `farCentre` (outside 5 km box),
        // while `longEnd` is 4,800 m west (inside 5 km box).
        let edgeItems = MapRules.nearby(store: RadarStore(radars: [r0, r1]), centre: farCentre, radius: 5_000, on: today)
        XCTAssertEqual(edgeItems.count, 1, "street is visible when any part enters the box, even if midpoint is off-screen")

        // Expired street with streetLines is not drawn.
        let expired = Radar(
            id: "ms-exp", kind: .mobileAnnounced, role: .point, start: leon,
            name: "Avenida Doble", validFrom: day(-5), validTo: day(-1), source: "murcia", attribution: "",
            street: "murcia-expired", streetLines: [shortPart, longPart]
        )
        XCTAssertTrue(MapRules.nearby(store: RadarStore(radars: [expired]), centre: leon, on: today).isEmpty)
    }

    /// Idle nearest-radar distance uses minimum distance to street polylines and stretch road polylines rather than
    /// only circle centres or stretch endpoints.
    func testNearestIdleUsesRoadPolylineDistancesForStreetsAndStretches() throws {
        // Street circle centre is 1,000 m east, but its road line passes right through `leon`.
        let streetStart = Geo.destination(from: leon, bearingDegrees: 90, metres: 1_000)
        let streetPoly = Polyline(vertices: [leon, streetStart])!
        let street = Radar(
            id: "st-0", kind: .mobileAnnounced, role: .point, start: streetStart,
            name: "Calle Cerca", validFrom: day(0), validTo: day(2), source: "murcia", attribution: "",
            street: "murcia-cerca", streetLines: [streetPoly]
        )
        let fixed = Radar(
            id: "fx-0", kind: .fixed, role: .point,
            start: Geo.destination(from: leon, bearingDegrees: 0, metres: 400),
            name: "Fijo", source: "dgt", attribution: ""
        )
        let nearestStreet = try XCTUnwrap(MapRules.nearestIdle(store: RadarStore(radars: [street, fixed]), near: leon, on: today))
        XCTAssertEqual(nearestStreet.radar.id, "st-0")
        XCTAssertEqual(nearestStreet.metres, 0, accuracy: 2, "distance to street polyline, not 1000 m circle centre")

        // Bowed stretch whose gates are 6 km away, but its snapped road polyline passes 50 m north of `leon`.
        let north50 = Geo.destination(from: leon, bearingDegrees: 0, metres: 50)
        let bowed = stretch(
            "bowed-idle",
            from: Geo.destination(from: leon, bearingDegrees: 270, metres: 6_000),
            to: Geo.destination(from: leon, bearingDegrees: 90, metres: 6_000)
        )
        let road = Polyline(vertices: [bowed.start, north50, bowed.end!])!
        let roads = RoadGeometry(shapes: [bowed.id: .line(road, gatesStart: [], gatesEnd: [])])
        let nearestStretch = try XCTUnwrap(MapRules.nearestIdle(store: RadarStore(radars: [bowed, fixed]), roads: roads, near: leon, on: today))
        XCTAssertEqual(nearestStretch.radar.id, "bowed-idle")
        XCTAssertEqual(nearestStretch.metres, 50, accuracy: 5, "distance to stretch road polyline, not 6 km gate")
    }

    /// The road index compares boxes: a road at the corner of the box is a candidate 6.4 km away with a 5 km radius.
    func testNearestIdleLeavesOutARoadBeyondTheRadius() throws {
        let corner = Geo.destination(from: Geo.destination(from: leon, bearingDegrees: 0, metres: 4_500), bearingDegrees: 90, metres: 4_500)
        let away = stretch("corner", from: corner, to: Geo.destination(from: corner, bearingDegrees: 45, metres: 6_000))
        let road = Polyline(vertices: [away.start, away.end!])!
        let roads = RoadGeometry(shapes: [away.id: .line(road, gatesStart: [], gatesEnd: [])])
        let store = RadarStore(radars: [away])
        XCTAssertEqual(roads.lineCandidates(near: leon, within: 5_000), ["corner"], "the boxes do meet")
        XCTAssertNil(MapRules.nearestIdle(store: store, roads: roads, near: leon, within: 5_000, on: today))
        let wider = try XCTUnwrap(MapRules.nearestIdle(store: store, roads: roads, near: leon, within: 7_000, on: today))
        XCTAssertEqual(wider.metres, 6_364, accuracy: 30)
    }

    func testOnlyTheSameAnnouncementIsMerged() {
        let points = [
            streetPoint("base", metres: 0), streetPoint("name", metres: 100, name: "Calle Menor"),
            streetPoint("source", metres: 200, source: "murcia"), streetPoint("date", metres: 300, from: -1),
            Radar(id: "fixed", kind: .fixed, role: .point, start: leon, name: "Calle Mayor", source: "leon", attribution: ""),
        ]
        XCTAssertEqual(Set(ids(points)), ["base", "name", "source", "date", "fixed"])
    }

    /// Panning to the edge of a street keeps its marker where it was: the whole street is one item or none.
    func testAStreetAtTheEdgeOfTheMapKeepsItsMarker() {
        let points = [streetPoint("in", metres: 4_500), streetPoint("mid", metres: 5_300), streetPoint("out", metres: 6_000)]
        XCTAssertEqual(ids(points), ["mid"])
        XCTAssertEqual(ids(points.map { streetPoint($0.id, metres: Geo.distance(leon, $0.start) + 20_000) }), [])
    }

    func testTheMapMovesOnlyWhenThePositionDid() {
        XCTAssertTrue(MapRules.hasMoved(from: nil, to: leon))
        XCTAssertFalse(MapRules.hasMoved(from: leon, to: Geo.destination(from: leon, bearingDegrees: 0, metres: 3)))
        XCTAssertTrue(MapRules.hasMoved(from: leon, to: Geo.destination(from: leon, bearingDegrees: 0, metres: 30)))
    }
}
