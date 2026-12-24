// Lane: location
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The state machine with the system replaced (`LocationEnvironment`): what opening the app starts, the one "Avisos"
// setting, a wake-up on a launch iOS did not mark, walking and driving in the same window, a stream that dies, and
// the fence after a pause.

import RadaresCore
import XCTest
@testable import RadaresAnunciados

final class LocationCoordinatorTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "io.github.geiserx.radares.tests.LocationCoordinatorTests"
    private let origin = Coordinate(latitude: 41.3, longitude: -1.9)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: DriveSession.stateMachineOnlyArgument)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// The live updates by hand: `send` reaches the stream that is open, `finish` ends it as the system would.
    private actor FakeStream {
        private(set) var starts = 0
        private var continuation: AsyncStream<StreamUpdate>.Continuation?

        func run(_ handler: @escaping @Sendable (StreamUpdate) async -> Void) async {
            let (updates, continuation) = AsyncStream.makeStream(of: StreamUpdate.self)
            starts += 1
            self.continuation = continuation
            for await update in updates { await handler(update) }
        }

        func send(_ fix: Fix) {
            continuation?.yield(StreamUpdate(fix: fix, isStationary: fix.isStationary, flags: [], receivedAt: Date()))
        }

        func finish() { continuation?.finish() }
    }

    private actor Motion {
        var summary: MotionSummary?
        func set(_ summary: MotionSummary?) { self.summary = summary }
    }

    private let stream = FakeStream()
    private let motion = Motion()

    private func coordinator(
        _ authorization: HealthInputs.LocationAuthorization = .always, foreground: Bool = true, lastKnown: Fix? = nil
    ) -> LocationCoordinator {
        let (stream, motion) = (stream, motion)
        return LocationCoordinator(environment: LocationEnvironment(
            suiteName: suite,
            usesCoreLocation: false,
            stream: { await stream.run($0) },
            activity: { _ in await motion.summary },
            authorization: { authorization },
            lastKnownFix: { lastKnown },
            isForeground: { foreground },
            retryDelay: { _ in .milliseconds(10) },
            refreshFeed: {}
        ))
    }

    private func fix(_ at: Date, metres: Double = 0, speed: Double?, stationary: Bool = false) -> Fix {
        Fix(
            coordinate: Geo.destination(from: origin, bearingDegrees: 90, metres: metres), timestamp: at, speed: speed,
            horizontalAccuracy: 5, isStationary: stationary
        )
    }

    private func eventually(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never happened: \(what)", file: file, line: line)
    }

    private func isPaused(_ c: LocationCoordinator) async -> Bool {
        if case .paused = await c.state { return true }
        return false
    }

    // MARK: Opening the app

    func testWhatASceneStarts() {
        func start(_ a: HealthInputs.LocationAuthorization, on: Bool = true, paused: Bool = false, _ state: DriveState = .idle) -> LocationRules.ForegroundStart {
            LocationRules.foregroundStart(authorization: a, warningsEnabled: on, pausedToday: paused, state: state)
        }
        XCTAssertEqual(start(.always), .probe, "the wake-ups can be kilometres late: the app does not wait for one")
        XCTAssertEqual(start(.whenInUse), .drive)
        XCTAssertEqual(start(.denied), .none)
        XCTAssertEqual(start(.always, on: false), .none)
        XCTAssertEqual(start(.always, paused: true), .none)
        for state in [DriveState.driving, .probing, .paused(since: Date())] {
            XCTAssertEqual(start(.always, state), .none)
            XCTAssertEqual(start(.whenInUse, state), .none)
        }
    }

    func testOpeningTheAppUnderAlwaysProbesAndMovingBecomesTheDrive() async {
        let c = coordinator()
        await c.startForegroundDriveIfWanted()
        let probing = await c.state
        XCTAssertEqual(probing, .probing)
        await eventually("the stream opens") { await stream.starts == 1 }
        let t0 = Date()
        for i in 0..<20 { await stream.send(fix(t0.addingTimeInterval(Double(i)), metres: Double(i) * 14, speed: 14)) }
        await eventually("driving") { await c.state == .driving }
        await c.stopDrive()
    }

    /// CarPlay connects with the phone locked in a pocket: the app is in the background and the probe starts all the same.
    func testCarPlayConnectingProbesWithTheAppInTheBackground() async {
        let c = coordinator(foreground: false)
        await c.startForegroundDriveIfWanted()
        let phone = await c.state
        XCTAssertEqual(phone, .idle, "only the car's scene may start from the background")
        await c.startForegroundDriveIfWanted(carPlay: true)
        let car = await c.state
        XCTAssertEqual(car, .probing)
        await eventually("the stream opens") { await stream.starts == 1 }
        await c.stopDrive()
    }

    /// Under While Using iOS delivers nothing to a start made in the background: that drive would hear no fix.
    func testCarPlayInTheBackgroundStartsNothingUnderWhileUsing() async {
        let c = coordinator(.whenInUse, foreground: false)
        await c.startForegroundDriveIfWanted(carPlay: true)
        let state = await c.state
        XCTAssertEqual(state, .idle)
    }

    /// Fast fixes with a slow one between each are GPS noise, not a drive.
    func testAProbeNeedsItsFastFixesInARow() async {
        let c = coordinator()
        await c.startForegroundDriveIfWanted()
        await eventually("the stream opens") { await stream.starts == 1 }
        let t0 = Date()
        for (i, speed) in [7, 0.5, 7, 0.5, 7].enumerated() { await stream.send(fix(t0.addingTimeInterval(Double(i)), speed: speed)) }
        try? await Task.sleep(for: .milliseconds(150))
        let probing = await c.state
        XCTAssertEqual(probing, .probing)
        // The last one above was fast: two more make three in a row, which also proves the five were read.
        for i in 5..<7 { await stream.send(fix(t0.addingTimeInterval(Double(i)), speed: 7)) }
        await eventually("driving") { await c.state == .driving }
        await c.stopDrive()
    }

    func testSittingStillDoesNotEndAProbeTheUserStarted() async {
        let c = coordinator()
        await c.startForegroundDriveIfWanted()
        await eventually("the stream opens") { await stream.starts == 1 }
        await stream.send(fix(Date(), speed: 0, stationary: true))
        try? await Task.sleep(for: .milliseconds(100))
        let state = await c.state
        XCTAssertEqual(state, .probing)
        await c.stopDrive()
    }

    func testUnderWhileUsingTheSceneStartsTheDrive() async {
        let c = coordinator(.whenInUse)
        await c.startForegroundDriveIfWanted()
        let state = await c.state
        XCTAssertEqual(state, .driving)
        await c.stopDrive()
    }

    // MARK: One setting

    func testWarningsAreOnUntilSwitchedOffAndTheAppArmsItself() async {
        let c = coordinator()
        let before = await c.wantsAlways
        XCTAssertFalse(before)
        await c.startForegroundDriveIfWanted()
        let (enabled, armed, taken) = await (c.warningsEnabled, c.wantsAlways, c.sessionTaken)
        XCTAssertTrue(enabled)
        XCTAssertTrue(armed, "the switch reads on, so the wake-ups must be armed")
        XCTAssertTrue(taken)
        await c.stopDrive()
    }

    func testTheStoredSwitchWinsOverAnOldArmedFlag() async {
        defaults.set(true, forKey: LocationCoordinator.wantsAlwaysKey)
        defaults.set(false, forKey: LocationCoordinator.warningsEnabledKey)
        let c = coordinator()
        await c.startForegroundDriveIfWanted()
        let (armed, state) = await (c.wantsAlways, c.state)
        XCTAssertFalse(armed)
        XCTAssertEqual(state, .idle)
    }

    func testSwitchingOffEndsTheDriveAndOnArmsAgain() async {
        let c = coordinator()
        await c.setWarningsEnabled(true)
        await c.startDrive(reason: .test)
        await c.setWarningsEnabled(false)
        let (off, offState) = await (c.wantsAlways, c.state)
        XCTAssertFalse(off)
        XCTAssertEqual(offState, .idle)
        XCTAssertNil(PersistedDrive.load(from: defaults))
        await c.setWarningsEnabled(true)
        let on = await c.wantsAlways
        XCTAssertTrue(on)
        await c.stopDrive()
    }

    // MARK: Wake-ups

    func testAWakeOnALaunchWithoutTheLocationKeyProbes() async {
        defaults.set(true, forKey: LocationCoordinator.wantsAlwaysKey)
        let c = coordinator(foreground: false)
        let background = await c.launchedInBackground
        XCTAssertFalse(background)
        await c.wake(source: .slc, flags: [], at: Date())
        let state = await c.state
        XCTAssertEqual(state, .probing)
        await c.stopDrive()
    }

    func testAWakeDuringPausarHoyArmsTheFenceAgainWithoutProbing() async throws {
        defaults.set(true, forKey: LocationCoordinator.wantsAlwaysKey)
        let c = coordinator(foreground: false, lastKnown: fix(Date(), speed: 0))
        await c.setPausedToday(true)
        await c.wake(source: .monitor, flags: [], at: Date())
        let state = await c.state
        XCTAssertEqual(state, .idle)
        let center = try XCTUnwrap(defaults.array(forKey: "fence.center") as? [Double], "the spent fence is armed again")
        XCTAssertEqual(center[0], origin.latitude, accuracy: 1e-6)
    }

    func testTheFenceIsNeverArmedAtAnOldPosition() {
        let now = Date()
        XCTAssertNil(LocationRules.fencePosition([fix(now.addingTimeInterval(-Thresholds.fenceFixMaxAgeSeconds - 1), speed: 0), nil], now: now))
        let newer = fix(now.addingTimeInterval(-5), metres: 500, speed: 0)
        XCTAssertEqual(LocationRules.fencePosition([fix(now.addingTimeInterval(-60), speed: 0), newer], now: now), newer.coordinate)
    }

    func testTheInitialPositionReplacesAFenceOnlyWhenRecent() {
        let now = Date()
        let old = fix(now.addingTimeInterval(-Thresholds.fenceFixMaxAgeSeconds - 1), metres: 5000, speed: 0)
        let recent = fix(now.addingTimeInterval(-5), metres: 5000, speed: 0)
        func fence(_ fix: Fix, present: Bool = true, spent: Bool = false, center: Coordinate? = nil, idle: Bool = true) -> Coordinate? {
            LocationRules.initialFence(newest: fix, present: present, spent: spent, center: center ?? origin, idle: idle, now: now)
        }
        XCTAssertNil(fence(old, spent: true), "a spent fence is not replaced at an old position")
        XCTAssertNil(fence(old), "nor one left behind")
        XCTAssertEqual(fence(recent, spent: true, center: recent.coordinate), recent.coordinate)
        XCTAssertEqual(fence(recent), recent.coordinate, "left behind")
        XCTAssertNil(fence(recent, center: recent.coordinate), "in place and unspent")
        XCTAssertNil(fence(recent, spent: true, idle: false), "the end of the probe moves it")
        XCTAssertEqual(fence(old, present: false, idle: false), old.coordinate, "any fence beats none")
    }

    // MARK: Walking

    func testWalkingToTheCarDoesNotEndADriveThatPauses() async {
        let c = coordinator()
        await c.setWarningsEnabled(true)
        await c.startDrive(reason: .test)
        await eventually("the stream opens") { await stream.starts == 1 }
        let t0 = Date()
        await motion.set(MotionSummary([MotionSample(start: t0.addingTimeInterval(-120), walking: true)]))
        await stream.send(fix(t0, speed: 14))
        await stream.send(fix(t0.addingTimeInterval(1), metres: 14, speed: 0, stationary: true))
        await eventually("paused") { await isPaused(c) }
        await stream.send(fix(t0.addingTimeInterval(2), metres: 14, speed: 0.5))
        try? await Task.sleep(for: .milliseconds(150))
        let still = await isPaused(c)
        XCTAssertTrue(still, "the walk came before the drive")
        await stream.send(fix(t0.addingTimeInterval(5), metres: 40, speed: 12))
        await eventually("driving again") { await c.state == .driving }
        await c.stopDrive()
    }

    func testWalkingAwayFromTheParkedCarEndsTheDrive() async {
        let c = coordinator()
        await c.setWarningsEnabled(true)
        await c.startDrive(reason: .test)
        await eventually("the stream opens") { await stream.starts == 1 }
        let t0 = Date()
        await motion.set(MotionSummary([MotionSample(start: t0.addingTimeInterval(30), walking: true)]))
        await stream.send(fix(t0, speed: 0, stationary: true))
        await eventually("paused") { await isPaused(c) }
        await stream.send(fix(t0.addingTimeInterval(60), metres: 40, speed: 1.2))
        await eventually("idle") { await c.state == .idle }
    }

    func testWalkingRules() {
        let rest = Date(timeIntervalSince1970: 1000)
        let after = MotionSummary([MotionSample(start: rest.addingTimeInterval(20), walking: true)])
        XCTAssertTrue(LocationRules.walkingEndsDrive(after, restingSince: rest, whenInUseOnly: false))
        XCTAssertFalse(LocationRules.walkingEndsDrive(after, restingSince: rest, whenInUseOnly: true), "nothing could start it again")
        XCTAssertFalse(LocationRules.walkingEndsDrive(nil, restingSince: rest, whenInUseOnly: false))
        let walkedThenDrove = MotionSummary([
            MotionSample(start: rest.addingTimeInterval(-60), walking: true),
            MotionSample(start: rest.addingTimeInterval(-10), automotive: true),
        ])
        XCTAssertNil(walkedThenDrove.walkingSince)
        XCTAssertFalse(LocationRules.walkingEndsDrive(walkedThenDrove, restingSince: rest, whenInUseOnly: false))
    }

    // MARK: The stream

    func testAStreamThatEndsDuringADriveStartsAgain() async {
        let c = coordinator()
        await c.setWarningsEnabled(true)
        await c.startDrive(reason: .test)
        await eventually("the stream opens") { await stream.starts == 1 }
        await stream.finish()
        await eventually("a second stream") { await stream.starts == 2 }
        let state = await c.state
        XCTAssertEqual(state, .driving)
        await c.stopDrive()
        try? await Task.sleep(for: .milliseconds(100))
        let starts = await stream.starts
        XCTAssertEqual(starts, 2, "a stopped drive opens no stream")
    }

    func testAStreamIsStaleOnlyAfterItsSilence() {
        let start = Date(timeIntervalSince1970: 1000)
        let limit = Thresholds.streamStaleSeconds
        XCTAssertFalse(LocationRules.streamIsStale(lastUpdateAt: nil, startedAt: start, now: start.addingTimeInterval(limit - 1)))
        XCTAssertTrue(LocationRules.streamIsStale(lastUpdateAt: nil, startedAt: start, now: start.addingTimeInterval(limit)))
        XCTAssertFalse(LocationRules.streamIsStale(lastUpdateAt: start.addingTimeInterval(20), startedAt: start, now: start.addingTimeInterval(limit)))
        XCTAssertEqual(LocationRules.retryDelay(attempt: 1), .seconds(1))
        XCTAssertEqual(LocationRules.retryDelay(attempt: 50), .seconds(Thresholds.streamRetryMaxSeconds))
    }

    func testAProbeLastsWhileSomethingMovesUpToItsLimit() {
        let start = Date(timeIntervalSince1970: 1000)
        let deadline = start.addingTimeInterval(Thresholds.probeSeconds)
        let now = deadline.addingTimeInterval(-1)
        XCTAssertEqual(LocationRules.probeDeadline(deadline, startedAt: start, speed: 0.5, now: now), deadline)
        XCTAssertGreaterThan(LocationRules.probeDeadline(deadline, startedAt: start, speed: 4, now: now), deadline)
        let max = start.addingTimeInterval(Thresholds.probeMaxSeconds)
        XCTAssertEqual(LocationRules.probeDeadline(max, startedAt: start, speed: 4, now: max.addingTimeInterval(-1)), max)
    }

    /// Wake-ups and scenes ask for more time through the same rule: none of them passes the limit.
    func testAWakeUpNeverExtendsAProbePastItsLimit() {
        let start = Date(timeIntervalSince1970: 1000)
        let max = start.addingTimeInterval(Thresholds.probeMaxSeconds)
        var deadline = start.addingTimeInterval(Thresholds.probeSeconds)
        for second in stride(from: 50.0, to: Thresholds.probeMaxSeconds, by: 50) {
            let now = start.addingTimeInterval(second)
            let next = LocationRules.extendedDeadline(deadline, startedAt: start, by: Thresholds.probeSeconds, now: now)
            XCTAssertGreaterThanOrEqual(next, deadline)
            XCTAssertLessThanOrEqual(next, max)
            deadline = next
        }
        XCTAssertEqual(deadline, max)
        let late = start.addingTimeInterval(Thresholds.probeMaxSeconds - 10)
        XCTAssertEqual(LocationRules.extendedDeadline(late, startedAt: start, by: Thresholds.probeForegroundSeconds, now: late), max)
    }
}
