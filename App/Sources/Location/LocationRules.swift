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
        let extended = max(deadline, now.addingTimeInterval(Thresholds.probeSeconds))
        return min(extended, startedAt.addingTimeInterval(Thresholds.probeMaxSeconds))
    }

    /// A stationary update ends a probe only when it had its time and nothing moved; one the user started runs to its
    /// deadline, because sitting still before leaving is what a driver does.
    static func stationaryEndsProbe(foreground: Bool, moved: Bool, startedAt: Date, now: Date) -> Bool {
        !foreground && !moved && now.timeIntervalSince(startedAt) >= Thresholds.probeStationaryGraceSeconds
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
