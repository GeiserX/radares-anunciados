// Lane: core
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The speed of a fix: the platform's when it is valid, else the displacement since an earlier fix over the time between
// them. A cold GPS, a tunnel exit or a network position often comes with no speed for many fixes, and a car that moves
// 200 m in ten seconds is driving whatever the platform marked. Pure over the fixes, like the rest of the engine.

import Foundation

public struct SpeedEstimator: Sendable {
    /// The earlier fixes inside the longest baseline window, oldest first.
    private var recent: [Fix] = []

    public init() {}

    /// `fix` with its speed filled in when the platform gave none and one can be derived.
    public mutating func resolve(_ fix: Fix) -> Fix {
        var resolved = fix
        resolved.speed = speed(for: fix)
        return resolved
    }

    /// The speed of `fix` in m/s, nil when the platform gave none and the positions do not tell. Every fix goes through
    /// here once, in order: it is also the baseline of the next ones.
    public mutating func speed(for fix: Fix) -> Double? {
        recent.removeAll { fix.timestamp.timeIntervalSince($0.timestamp) > Thresholds.courseFallbackMaxWindowSeconds }
        let earlier = recent
        // A late, older fix is no baseline for the ones after it.
        if recent.last.map({ $0.timestamp < fix.timestamp }) ?? true { recent.append(fix) }
        if let speed = fix.speed, speed >= 0 { return speed }
        return Self.derived(for: fix, from: earlier)
    }

    /// The displacement from the most recent of `earlier` far enough behind to stand out of the GPS error of both fixes
    /// together: a parked phone whose position jumps from one edge of its accuracy circle to the other has not moved.
    /// The most recent one, so the figure falls as soon as the car stops. No fix that far behind for
    /// `derivedStillSeconds` means standing still, unless the positions are too coarse to say even that.
    static func derived(for fix: Fix, from earlier: [Fix]) -> Double? {
        func seconds(_ other: Fix) -> Double { fix.timestamp.timeIntervalSince(other.timestamp) }
        if let baseline = earlier.last(where: { other in
            seconds(other) > 0 && Geo.distance(other.coordinate, fix.coordinate)
                >= max(Thresholds.courseFallbackMinM, fix.horizontalAccuracy + other.horizontalAccuracy)
        }) {
            let speed = Geo.distance(baseline.coordinate, fix.coordinate) / seconds(baseline)
            return speed <= Thresholds.derivedSpeedMaxMps ? speed : nil
        }
        guard let oldest = earlier.first, seconds(oldest) >= Thresholds.derivedStillSeconds,
              max(fix.horizontalAccuracy, oldest.horizontalAccuracy) <= Thresholds.courseFallbackMinM else { return nil }
        return Geo.distance(oldest.coordinate, fix.coordinate) / seconds(oldest)
    }
}
