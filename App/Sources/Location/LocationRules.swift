// Lane: location
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The decisions of the location lane that need no system object, in one place so each has a test: what opening the app
// starts, when the app arms itself, when a probe ends, when a pause ends by walking, where the fence may be re-armed,
// and when a stream counts as dead.

import Foundation
import RadaresCore

enum LocationRules {
    enum ForegroundStart: Sendable, Hashable {
        case none
        /// Listen for a while and become a drive once the car moves.
        case probe
        case drive
    }

    /// What a scene coming to the front (the phone's or CarPlay's) starts. Under Always a probe: the wake-ups can be
    /// kilometres late, and a driver who opens the app is about to drive. Under While Using the drive itself (design
    /// 3.4): the foreground is the only start iOS allows there.
    static func foregroundStart(
        authorization: HealthInputs.LocationAuthorization, warningsEnabled: Bool, pausedToday: Bool, state: DriveState
    ) -> ForegroundStart {
        guard warningsEnabled, !pausedToday, state == .idle else { return .none }
        switch authorization {
        case .always: return .probe
        case .whenInUse: return .drive
        case .notDetermined, .denied, .restricted: return .none
        }
    }

    /// The "Avisos" switch as stored: on until the user turns it off.
    static func warningsEnabled(stored: Any?) -> Bool {
        stored as? Bool ?? true
    }

    /// The app arms itself whenever it may: the switch is not off and there is a location permission.
    static func shouldArm(warningsEnabled: Bool, authorization: HealthInputs.LocationAuthorization) -> Bool {
        warningsEnabled && (authorization == .always || authorization == .whenInUse)
    }

    /// The deadline of a probe after a fix at `speed`: another `probeSeconds` while something moves, up to `probeMaxSeconds`.
    static func probeDeadline(_ deadline: Date, startedAt: Date, speed: Double?, now: Date) -> Date {
        guard let speed, speed >= Thresholds.probeMovingSpeedMps else { return deadline }
        return extendedDeadline(deadline, startedAt: startedAt, by: Thresholds.probeSeconds, now: now)
    }

    /// At least `seconds` more from `now`, never past `probeMaxSeconds` from the start, whatever asks for it: a fix that
    /// moves, a wake-up, a scene.
    static func extendedDeadline(_ deadline: Date, startedAt: Date, by seconds: Double, now: Date) -> Date {
        min(max(deadline, now.addingTimeInterval(seconds)), startedAt.addingTimeInterval(Thresholds.probeMaxSeconds))
    }

    /// A stationary update ends a background probe only when it had its time and nothing moved. One a scene started does
    /// not end here: CarPlay's runs to its deadline, the opened app's follows `stillDeadline`.
    static func stationaryEndsProbe(foreground: Bool, moved: Bool, startedAt: Date, now: Date) -> Bool {
        !foreground && !moved && now.timeIntervalSince(startedAt) >= Thresholds.probeStationaryGraceSeconds
    }

    /// The still fixes in a row of a probe, after `fix`. Those before `probeSettleSeconds` do not count, a moving one
    /// starts the count again, and one with no speed at all says nothing either way.
    static func stillFixes(_ count: Int, after fix: Fix, startedAt: Date, now: Date) -> Int {
        guard now.timeIntervalSince(startedAt) >= Thresholds.probeSettleSeconds else { return 0 }
        if let speed = fix.speed { return speed < Thresholds.stationaryMaxSpeedMps ? count + 1 : 0 }
        return fix.isStationary ? count + 1 : count
    }

    /// When a probe the user started by opening the app ends because the phone is clearly still; nil leaves its deadline
    /// alone. Never once something moved (a red light is not the end) or a wake-up joined it. A speed at or above
    /// `stationaryMaxSpeedMps` overrides a stale stationary flag.
    static func stillDeadline(
        opened: Bool, moved: Bool, woken: Bool, stationary: Bool, speed: Double? = nil, stillFixes: Int, startedAt: Date, now: Date
    ) -> Date? {
        guard opened, !moved, !woken else { return nil }
        if stillFixes >= Thresholds.probeStillFixes { return now }
        let trulyStationary = stationary && (speed.map { $0 < Thresholds.stationaryMaxSpeedMps } ?? true)
        return trulyStationary ? max(now, startedAt.addingTimeInterval(Thresholds.probeStationarySeconds)) : nil
    }

    /// The driver left the car: walking is the latest activity and began after the car came to rest. Walking to the car
    /// before the drive is in the same window and says nothing. Never under While Using: iOS allows no new start from
    /// the background there, so a drive ended by mistake would stay ended.
    static func walkingEndsDrive(_ motion: MotionSummary?, restingSince: Date, whenInUseOnly: Bool) -> Bool {
        guard !whenInUseOnly, let motion, !motion.automotive, let walkingSince = motion.walkingSince else { return false }
        return walkingSince >= restingSince
    }

    /// Where the fence may be armed: the newest known position, if it is recent. A fence armed where the phone no
    /// longer is fires at once.
    static func fencePosition(_ candidates: [Fix?], now: Date) -> Coordinate? {
        candidates.compactMap { $0 }
            .filter { now.timeIntervalSince($0.timestamp) <= Thresholds.fenceFixMaxAgeSeconds }
            .max { $0.timestamp < $1.timestamp }?.coordinate
    }

    /// Where the cached position of a start arms the fence; nil leaves it as it is. `newest` is the newest fix known, the
    /// cached one included. A missing fence is armed whatever the state and the age: any fence beats none. One that
    /// exists is replaced only while idle, only when spent or left behind, and only at a recent position.
    static func initialFence(newest: Fix, present: Bool, spent: Bool, center: Coordinate?, idle: Bool, now: Date) -> Coordinate? {
        guard present else { return newest.coordinate }
        guard idle, let here = fencePosition([newest], now: now) else { return nil }
        let leftBehind = center.map { Geo.distance($0, here) > Thresholds.fenceRadiusM } ?? true
        return spent || leftBehind ? here : nil
    }

    /// No update for `streamStaleSeconds`, counted from the stream's start when none came at all.
    static func streamIsStale(lastUpdateAt: Date?, startedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(max(lastUpdateAt ?? startedAt, startedAt)) >= Thresholds.streamStaleSeconds
    }

    /// The first significant-change delivery after a start is the cached position, not movement, when a scene is in
    /// front (the user made the launch), when it is old, or when it is where the car was parked.
    static func isCachedDelivery(_ fix: Fix, startedAt: Date, foreground: Bool, fenceCenter: Coordinate?) -> Bool {
        if foreground { return true }
        if startedAt.timeIntervalSince(fix.timestamp) > Thresholds.slcStaleSeconds { return true }
        guard let fenceCenter else { return false }
        return Geo.distance(fix.coordinate, fenceCenter) <= Thresholds.slcUnmovedM
    }

    /// The wait before attempt `attempt` (1, 2, 3...) to restart something that ended: 1, 2, 4... seconds, capped.
    static func retryDelay(attempt: Int) -> Duration {
        .seconds(min(Thresholds.streamRetryMaxSeconds, pow(2, Double(max(0, min(attempt - 1, 10))))))
    }
}
