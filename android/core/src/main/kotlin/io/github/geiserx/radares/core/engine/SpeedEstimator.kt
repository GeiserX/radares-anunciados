// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Engine/SpeedEstimator.swift.
// The speed of a fix: the platform's when it is valid, else the displacement since an earlier fix over the time between
// them. A cold GPS, a tunnel exit or a network position often comes with no speed for many fixes, and a car that moves
// 200 m in ten seconds is driving whatever the platform marked. Pure over the fixes, like the rest of the engine.

package io.github.geiserx.radares.core.engine

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.secondsSince
import kotlin.math.max

class SpeedEstimator {
    /// The earlier fixes inside the longest baseline window, oldest first.
    private val recent = mutableListOf<Fix>()

    /// The speed of `fix` in m/s, null when the platform gave none and the positions do not tell. Every fix goes through
    /// here once, in order: it is also the baseline of the next ones.
    fun speed(fix: Fix): Double? {
        // After a backward clock step, start a new baseline on the corrected clock.
        if (recent.isNotEmpty() && fix.timestamp.isBefore(recent.last().timestamp)) recent.clear()
        recent.removeAll { fix.timestamp.secondsSince(it.timestamp) > Thresholds.courseFallbackMaxWindowSeconds }
        val earlier = recent.toList()
        if (earlier.isEmpty() || earlier.last().timestamp.isBefore(fix.timestamp)) recent.add(fix)
        val platform = fix.speed
        if (platform != null && platform >= 0) return platform
        return derived(fix, earlier)
    }

    companion object {
        /// The displacement from the most recent of `earlier` far enough behind to stand out of the GPS error of both
        /// fixes together: a parked phone whose position jumps from one edge of its accuracy circle to the other has
        /// not moved. The most recent one, so the figure falls as soon as the car stops. No fix that far behind for
        /// `derivedStillSeconds` means standing still, unless the positions are too coarse to say even that.
        internal fun derived(fix: Fix, earlier: List<Fix>): Double? {
            fun seconds(other: Fix) = fix.timestamp.secondsSince(other.timestamp)
            val baseline = earlier.lastOrNull { other ->
                seconds(other) > 0 && Geo.distance(other.coordinate, fix.coordinate) >=
                    max(Thresholds.courseFallbackMinM, fix.horizontalAccuracy + other.horizontalAccuracy)
            }
            if (baseline != null) {
                val speed = Geo.distance(baseline.coordinate, fix.coordinate) / seconds(baseline)
                return speed.takeIf { it <= Thresholds.derivedSpeedMaxMps }
            }
            val oldest = earlier.firstOrNull() ?: return null
            if (seconds(oldest) < Thresholds.derivedStillSeconds) return null
            if (max(fix.horizontalAccuracy, oldest.horizontalAccuracy) > Thresholds.courseFallbackMinM) return null
            return Geo.distance(oldest.coordinate, fix.coordinate) / seconds(oldest)
        }
    }
}
