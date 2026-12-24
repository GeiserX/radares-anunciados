// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import RadaresCore

final class DrivingDetectorTests: XCTestCase {
    let p = Coordinate.at(41.3, -1.9)

    func fix(_ seconds: Double, speed: Double?, stationary: Bool = false) -> Fix {
        makeFix(p, t: t0.addingTimeInterval(seconds), speed: speed, course: 0, stationary: stationary)
    }

    func testThreeFastFixesInARowStartADrive() {
        var d = DrivingDetector()
        XCTAssertEqual(d.ingest(fix(0, speed: 7)), .none)
        XCTAssertEqual(d.ingest(fix(1, speed: 2)), .none, "a slow fix starts the count again")
        XCTAssertEqual(d.ingest(fix(2, speed: 7)), .none)
        XCTAssertEqual(d.ingest(fix(3, speed: 6)), .none)
        XCTAssertEqual(d.ingest(fix(4, speed: 6)), .started)
        XCTAssertEqual(d.phase, .driving)
        XCTAssertEqual(d.ingest(fix(5, speed: 30)), .none)
    }

    func testFastFixesBetweenSlowOnesAreNotADrive() {
        var d = DrivingDetector()
        for (s, speed) in [7, 0.5, 7, 0.5, 7, 0.5, 7].enumerated() {
            XCTAssertEqual(d.ingest(fix(Double(s), speed: speed)), .none, "\(s)")
        }
        XCTAssertEqual(d.phase, .idle)
    }

    /// No speed and no movement to derive one from: the fix is unknown, not slow.
    func testAFixWithNoSpeedAtAllKeepsTheCount() {
        var d = DrivingDetector()
        XCTAssertEqual(d.ingest(fix(0, speed: 7)), .none)
        XCTAssertEqual(d.ingest(fix(1, speed: 7)), .none)
        XCTAssertEqual(d.ingest(fix(2, speed: nil)), .none)
        XCTAssertEqual(d.ingest(fix(3, speed: 7)), .started)
    }

    /// A parked phone jumping between two places 20 m apart, both inside its 10 m accuracy of where it is.
    func testJitterInsideTheAccuracyOfBothFixesIsNotADrive() {
        var d = DrivingDetector()
        for s in 0..<60 {
            let at = Geo.destination(from: p, bearingDegrees: s % 2 == 0 ? 90 : 270, metres: 9.9)
            let fix = makeFix(at, t: t0.addingTimeInterval(Double(s) * 2), speed: nil, course: nil, accuracy: 10)
            XCTAssertEqual(d.ingest(fix), .none, "\(s)")
        }
    }

    /// The platform marks every speed invalid (a cold GPS): the positions say 10 m/s, and that starts the drive.
    func testADriveStartsFromPositionsWhenTheSpeedIsInvalid() {
        var moving = DrivingDetector()
        var signals: [DriveSignal] = []
        for s in 0..<8 {
            let at = Geo.destination(from: p, bearingDegrees: 90, metres: Double(s) * 10)
            signals.append(moving.ingest(makeFix(at, t: t0.addingTimeInterval(Double(s)), speed: nil, course: nil)))
        }
        XCTAssertEqual(signals.filter { $0 == .started }.count, 1, "\(signals)")

        var still = DrivingDetector()
        for s in 0..<60 {
            let at = Geo.destination(from: p, bearingDegrees: Double(s * 97 % 360), metres: 5)
            XCTAssertEqual(still.ingest(makeFix(at, t: t0.addingTimeInterval(Double(s)), speed: nil, course: nil)), .none, "GPS wander is not a drive")
        }
    }

    func testStationaryResetsTheCountAndPausesADrive() {
        var d = DrivingDetector()
        _ = d.ingest(fix(0, speed: 7))
        _ = d.ingest(fix(1, speed: 7))
        XCTAssertEqual(d.ingest(fix(2, speed: 0, stationary: true)), .none)
        XCTAssertEqual(d.ingest(fix(3, speed: 7)), .none, "the count restarted")
        _ = d.ingest(fix(4, speed: 7))
        XCTAssertEqual(d.ingest(fix(5, speed: 7)), .started)
        XCTAssertEqual(d.ingest(fix(6, speed: 0, stationary: true)), .paused)
        XCTAssertEqual(d.phase, .paused(since: t0.addingTimeInterval(6)))
    }

    func testTwoMinutesUnderOneMetrePerSecondPauses() {
        var d = DrivingDetector()
        for s in 0..<3 { _ = d.ingest(fix(Double(s), speed: 10)) }
        for s in 3..<122 { XCTAssertEqual(d.ingest(fix(Double(s), speed: 0.5)), .none, "\(s)") }
        XCTAssertEqual(d.ingest(fix(123, speed: 0.5)), .paused)

        var jam = DrivingDetector()
        for s in 0..<3 { _ = jam.ingest(fix(Double(s), speed: 10)) }
        for s in 3..<100 { _ = jam.ingest(fix(Double(s), speed: 0.5)) }
        XCTAssertEqual(jam.ingest(fix(100, speed: 2)), .none, "a creep resets the slow clock")
        for s in 101..<220 { XCTAssertEqual(jam.ingest(fix(Double(s), speed: 0.5)), .none, "\(s)") }
    }

    func testResumeWithinTenMinutesContinuesTheDrive() {
        var d = DrivingDetector()
        for s in 0..<3 { _ = d.ingest(fix(Double(s), speed: 10)) }
        XCTAssertEqual(d.ingest(fix(3, speed: 0, stationary: true)), .paused)
        XCTAssertEqual(d.ingest(fix(200, speed: 2)), .none, "under 3 m/s is not a resume")
        XCTAssertEqual(d.ingest(fix(9 * 60, speed: 4)), .resumed)
        XCTAssertEqual(d.phase, .driving)
    }

    func testResumeAfterTenMinutesEndsTheDrive() {
        var d = DrivingDetector()
        for s in 0..<3 { _ = d.ingest(fix(Double(s), speed: 10)) }
        _ = d.ingest(fix(3, speed: 0, stationary: true))
        XCTAssertEqual(d.ingest(fix(11 * 60, speed: 8)), .ended)
        XCTAssertEqual(d.phase, .idle)
        XCTAssertEqual(d.ingest(fix(11 * 60 + 1, speed: 8)), .none)
        XCTAssertEqual(d.ingest(fix(11 * 60 + 2, speed: 8)), .started, "the fast fix that ended the pause counts toward the re-probe")
    }
}
