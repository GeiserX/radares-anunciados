// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Whole drives over synthetic radars for the rules a single-pass vector cannot show: the return trip past a radar first
// met from the other side, the voice after the pacing gap, positions without a speed, sparse fixes, and a feed swapped
// in the middle of a drive.

import XCTest
@testable import RadaresCore

final class AlertEngineTripTests: XCTestCase {
    private let gate = Coordinate.at(41.3, -1.9)

    private func engine(_ radars: [Radar], ledger: PassLedger = PassLedger()) -> AlertEngine {
        AlertEngine(store: RadarStore(radars: radars), ledger: ledger, locale: Fixtures.es)
    }

    private func warnings(_ events: [AlertEvent]) -> [Level] {
        events.compactMap { if case .warn(let level) = $0.kind { level } else { nil } }
    }

    private func drive(_ engine: AlertEngine, _ fixes: [Fix]) -> [AlertEvent] {
        fixes.flatMap { engine.ingest($0) }
    }

    /// Out against the monitored flow, a U-turn 600 m past the radar, back with it three minutes later: far inside the
    /// ten-minute cooldown, and the way back is the one that can cost a fine.
    func testTheReturnTripWarnsInFullAfterAnOppositePass() {
        for confidence in [DirectionConfidence.high, .low] {
            let radar = Radar(id: "r", kind: .fixed, role: .point, start: gate, name: "r", bearing: 90, directionConfidence: confidence, source: "t", attribution: "")
            let engine = engine([radar])
            let out = drive(engine, straightFixes(gate: gate, course: 270, speed: 25, metresBefore: 1000, metresAfter: 600))
            XCTAssertEqual(warnings(out), [.visual], "\(confidence)")
            let back = drive(engine, straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 600, start: t0.addingTimeInterval(180)))
            XCTAssertEqual(warnings(back), [.full], "\(confidence)")
            XCTAssertNotNil(back.first?.phrase)
            let again = drive(engine, straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 600, start: t0.addingTimeInterval(400)))
            XCTAssertEqual(warnings(again), [], "the full warning spends the pass as before")
        }
    }

    /// The mirror: a full warning out keeps the opposite way back quiet.
    func testAnOppositeReturnAfterAFullPassStaysQuiet() {
        let radar = makeRadar(id: "r", start: gate, bearing: 90)
        let engine = engine([radar])
        XCTAssertEqual(warnings(drive(engine, straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 600))), [.full])
        XCTAssertEqual(warnings(drive(engine, straightFixes(gate: gate, course: 270, speed: 25, metresBefore: 1000, metresAfter: 600, start: t0.addingTimeInterval(180)))), [])
    }

    /// An average-speed section shown for the other flow is entered on the way back.
    func testASectionShownOppositeIsEnteredOnTheReturn() {
        let end = Geo.destination(from: gate, bearingDegrees: 90, metres: 3000)
        let section = makeRadar(id: "s", kind: .section, role: .averageSpeedSection, start: gate, end: end, bearing: 90)
        let engine = engine([section])
        let out = drive(engine, straightFixes(gate: end, course: 270, speed: 30, metresBefore: 1200, metresAfter: 4000))
        XCTAssertEqual(out.map(\.kind), [.warn(.visual)], "shown once, not on every fix")
        let back = drive(engine, straightFixes(gate: gate, course: 90, speed: 30, metresBefore: 1200, metresAfter: 3500, start: t0.addingTimeInterval(240)))
        XCTAssertEqual(back.map(\.kind), [.stretchEntered, .stretchExited(.farGate)])
    }

    /// The second radar fires inside the 8 s gap and is shown; once the gap is over it is spoken, once.
    func testARadarDemotedByThePacingGapIsSpokenAfterIt() throws {
        let second = Geo.destination(from: gate, bearingDegrees: 90, metres: 120)
        let engine = engine([makeRadar(id: "a", start: gate), makeRadar(id: "b", start: second)])
        var log: [(Date, AlertEvent)] = []
        for fix in straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 400) {
            log += engine.ingest(fix).map { (fix.timestamp, $0) }
        }
        let a = try XCTUnwrap(log.first { $0.1.radar?.id == "a" })
        let b = log.filter { $0.1.radar?.id == "b" }
        XCTAssertEqual(warnings(b.map(\.1)), [.visual, .full])
        XCTAssertNil(b[0].1.phrase)
        XCTAssertNotNil(b[1].1.phrase)
        XCTAssertEqual(b[1].0.timeIntervalSince(a.0), Thresholds.pacingSeconds)
    }

    /// Under 60 m the sentence would end after the radar, so a gap that ends there upgrades nothing.
    func testNoUpgradeWhenTheGapEndsTooClose() {
        // A relaunch with b demoted before it: the engine needs two fixes to see it closing, and by then it is under 60 m.
        let b = makeRadar(id: "b", start: gate)
        var ledger = PassLedger()
        ledger.upsert(PassLedger.Entry(id: "b", firedAt: t0, level: .visual, paced: true))
        let engine = engine([b], ledger: ledger)
        let events = drive(engine, straightFixes(gate: gate, course: 90, speed: 20, metresBefore: 95, metresAfter: 0))
        XCTAssertEqual(warnings(events), [], "\(events.map(\.kind))")
    }

    /// The radar the combined sentence named was heard: it is not said again after the gap.
    func testTheRadarNamedInTheCombinedSentenceIsNotRepeated() throws {
        let vector = try Vector.load("pair-123m-same-fix")
        let engine = AlertEngine(store: try Fixtures.sampleStore(), ledger: PassLedger(), locale: Fixtures.es)
        XCTAssertEqual(warnings(drive(engine, vector.fixList)), [.full, .visual])
    }

    /// No speed and no course from the platform on any fix, at 120 km/h: both come from the positions, and the warn
    /// distance is the one of 120 km/h, not the 300 m floor.
    func testAWarningWithNeitherSpeedNorCourseFromThePlatform() throws {
        let fixes = straightFixes(gate: gate, course: 90, speed: 33.3, metresBefore: 1500, metresAfter: 200).map { fix in
            makeFix(fix.coordinate, t: fix.timestamp, speed: nil, course: nil)
        }
        let events = drive(engine([makeRadar(id: "r", start: gate)]), fixes)
        XCTAssertEqual(warnings(events), [.full])
        XCTAssertEqual(try XCTUnwrap(events.first?.distance), 833, accuracy: 50)
    }

    /// One fix every eight seconds, no course: the previous fix is outside the 5 s window of the 1 Hz case, and with
    /// it no course existed and nothing ever fired.
    func testSparseFixesStillGetACourseAndAWarning() {
        let all = straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 2000, metresAfter: 200, courseInFix: false)
        let sparse = all.enumerated().filter { $0.offset % 8 == 0 }.map(\.element)
        XCTAssertEqual(warnings(drive(engine([makeRadar(id: "r", start: gate)]), sparse)), [.full])
    }

    func testTheCourseWindowFollowsTheFixInterval() {
        XCTAssertEqual(AlertEngine.courseWindow(interval: nil), 5)
        XCTAssertEqual(AlertEngine.courseWindow(interval: 1), 5)
        XCTAssertEqual(AlertEngine.courseWindow(interval: 10), 20)
        XCTAssertEqual(AlertEngine.courseWindow(interval: 300), 30, "a tunnel does not stretch it for ever")
    }

    /// A walker between sparse fixes has moved far enough for the 15 m floor, but not at road speed.
    func testSparseFixesAtWalkingPaceGetNoCourse() {
        let engine = engine([makeRadar(id: "r", start: gate)])
        for fix in straightFixes(gate: gate, course: 90, speed: 1.4, metresBefore: 280, metresAfter: 0, courseInFix: false).enumerated().filter({ $0.offset % 15 == 0 }).map(\.element) {
            XCTAssertTrue(engine.ingest(fix).isEmpty)
            XCTAssertNil(engine.snapshot.courseDegrees)
        }
    }

    /// A download lands between the warning and the radar: the new store takes over, the warning is not repeated, the
    /// pass is still seen, and a radar that only the new feed has warns.
    func testAFeedSwappedMidDriveKeepsWhatFired() {
        let next = Geo.destination(from: gate, bearingDegrees: 90, metres: 3000)
        let engine = engine([makeRadar(id: "old", start: gate)])
        let fixes = straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 3300)
        var events: [AlertEvent] = []
        for (i, fix) in fixes.enumerated() {
            events += engine.ingest(fix)
            if i == 20 {
                XCTAssertEqual(warnings(events), [.full])
                let closed = engine.replace(store: RadarStore(radars: [makeRadar(id: "old", start: gate), makeRadar(id: "new", start: next)]), roads: nil)
                XCTAssertTrue(closed.isEmpty, "the warned radar is still in the feed")
            }
        }
        XCTAssertEqual(events.map { "\($0.kind == .passed ? "passed" : "warn") \($0.radar?.id ?? "-")" }, ["warn old", "passed old", "warn new", "passed new"])
    }

    func testAFiredRadarTheNewFeedDroppedIsClosed() {
        let engine = engine([makeRadar(id: "old", start: gate)])
        _ = drive(engine, Array(straightFixes(gate: gate, course: 90, speed: 25, metresBefore: 1000, metresAfter: 0).prefix(20)))
        XCTAssertNil(engine.ledger.entry(for: "old")?.passedAt)
        XCTAssertEqual(engine.ledger.entries.count, 1)
        let closed = engine.replace(store: RadarStore(radars: []), roads: nil)
        XCTAssertNotNil(engine.ledger.entry(for: "old")?.passedAt)
        XCTAssertEqual(closed.map(\.kind), [.passed], "the surfaces take its notification down")
        XCTAssertEqual(closed.first?.radar?.id, "old")
        XCTAssertNil(closed.first?.phrase, "silently")
        XCTAssertNotEqual(engine.snapshot.content.phase, .passed, "nobody drove past it")
        XCTAssertTrue(engine.replace(store: RadarStore(radars: []), roads: nil).isEmpty, "once")
    }

    /// The opposite flow of a high-confidence bearing posted nothing, so there is nothing to take down.
    func testAHiddenRadarTheNewFeedDroppedIsClosedWithoutAnEvent() {
        let engine = engine([makeRadar(id: "hidden", start: gate)], ledger: PassLedger(entries: [
            PassLedger.Entry(id: "hidden", firedAt: t0, level: .visual, hidden: true, opposite: true),
        ]))
        XCTAssertTrue(engine.replace(store: RadarStore(radars: []), roads: nil).isEmpty)
        XCTAssertNotNil(engine.ledger.entry(for: "hidden")?.passedAt)
    }
}

final class SpeedEstimatorTests: XCTestCase {
    private let p = Coordinate.at(41.3, -1.9)

    private func fix(_ seconds: Double, metres: Double, speed: Double? = nil, accuracy: Double = 5) -> Fix {
        makeFix(Geo.destination(from: p, bearingDegrees: 90, metres: metres), t: t0.addingTimeInterval(seconds), speed: speed, course: nil, accuracy: accuracy)
    }

    func testAValidPlatformSpeedWins() {
        var e = SpeedEstimator()
        XCTAssertEqual(e.speed(for: fix(0, metres: 0, speed: 3)), 3)
        XCTAssertEqual(e.speed(for: fix(1, metres: 100, speed: 4)), 4)
        XCTAssertEqual(try XCTUnwrap(e.speed(for: fix(2, metres: 120, speed: -1))), 20, accuracy: 0.1, "negative is invalid")
    }

    func testDisplacementOverTime() throws {
        var e = SpeedEstimator()
        XCTAssertNil(e.speed(for: fix(0, metres: 0)), "one position says nothing")
        XCTAssertEqual(try XCTUnwrap(e.speed(for: fix(10, metres: 200))), 20, accuracy: 0.1)
    }

    func testMovementInsideTheErrorIsNotASpeedAndAJumpIsNotACar() {
        var coarse = SpeedEstimator()
        _ = coarse.speed(for: fix(0, metres: 0, accuracy: 500))
        XCTAssertNil(coarse.speed(for: fix(10, metres: 300, accuracy: 500)), "a cell position wandering by 300 m")
        var jump = SpeedEstimator()
        _ = jump.speed(for: fix(0, metres: 0))
        XCTAssertNil(jump.speed(for: fix(1, metres: 900)))
        var backwards = SpeedEstimator()
        _ = backwards.speed(for: fix(10, metres: 0))
        XCTAssertNil(backwards.speed(for: fix(5, metres: 100)), "an older fix delivered late")
    }

    func testTheFigureFallsWhenTheCarStops() throws {
        var e = SpeedEstimator()
        for s in 0..<10 { _ = e.speed(for: fix(Double(s), metres: Double(s) * 20)) }
        var last: Double?
        for s in 10..<40 { last = e.speed(for: fix(Double(s), metres: 180)) }
        XCTAssertLessThan(try XCTUnwrap(last), Thresholds.pauseSlowSpeedMps)
    }
}
