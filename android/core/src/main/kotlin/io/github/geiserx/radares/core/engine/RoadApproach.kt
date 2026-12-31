// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Engine/RoadApproach.swift.

package io.github.geiserx.radares.core.engine

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.roads.Polyline
import io.github.geiserx.radares.core.secondsSince
import java.time.Instant
import kotlin.math.abs

data class RoadHistory(val polylineIndex: Int, val along: Double, val at: Instant, val distances: List<Double> = emptyList())
data class PolylineMatch(val polylineIndex: Int, val projection: Polyline.Projection, val forward: Boolean)
data class RoadMatch(val approach: Approach, val history: RoadHistory)

object RoadApproach {
    fun lateralLimit(accuracy: Double) = maxOf(Thresholds.roadMatchLateralM, Thresholds.roadMatchAccuracyFactor * accuracy)

    // On a switchback the nearest leg may face the wrong way. Filter before choosing the closest segment.
    fun match(
        polylines: List<Polyline>,
        point: Coordinate,
        course: Double?,
        accuracy: Double,
        forward: Boolean = true,
        backward: Boolean = false,
        previous: RoadHistory? = null,
        now: Instant? = null,
        speedMps: Double? = null,
    ): PolylineMatch? {
        val limit = lateralLimit(accuracy)
        val jump = if (previous != null && now != null) {
            val dt = maxOf(0.0, now.secondsSince(previous.at))
            Thresholds.roadAlongJumpFactor * maxOf(0.0, speedMps ?: 0.0) * dt + Thresholds.roadAlongJumpFloorM
        } else Double.POSITIVE_INFINITY
        var best: PolylineMatch? = null
        for ((index, line) in polylines.withIndex()) {
            for (p in line.projections(point)) {
                if (p.lateralMetres > limit || p.lateralMetres >= (best?.projection?.lateralMetres ?: Double.POSITIVE_INFINITY)) continue
                val withLine = when {
                    course == null -> forward
                    forward && Geo.angleDiff(course, p.segmentBearing) <= Thresholds.roadMatchCourseDeg -> true
                    backward && Geo.angleDiff(course, Geo.normalize(p.segmentBearing + 180)) <= Thresholds.roadMatchCourseDeg -> false
                    else -> continue
                }
                if (previous?.polylineIndex == index && abs(p.alongMetres - previous.along) > jump) continue
                best = PolylineMatch(index, p, withLine)
            }
        }
        return best
    }

    fun minLateral(lines: List<Polyline>, point: Coordinate) = lines.minOfOrNull { it.distance(point) } ?: Double.POSITIVE_INFINITY

    fun evaluate(
        approaches: List<Polyline>, fix: Fix, course: Double, speedMps: Double?,
        previous: RoadHistory?, warnDistance: Double,
    ): RoadMatch? {
        val m = match(approaches, fix.coordinate, course, fix.horizontalAccuracy,
            previous = previous, now = fix.timestamp, speedMps = speedMps ?: fix.speed) ?: return null
        val along = m.projection.alongMetres
        val distance = approaches[m.polylineIndex].length - along
        val earlier = previous?.takeIf { it.polylineIndex == m.polylineIndex }?.distances.orEmpty()
        val approach = Approach(
            ahead = distance > 0,
            closing = ApproachEvaluator.isClosing(earlier, distance),
            inRange = distance <= warnDistance,
            directionMatch = true,
            late = (earlier.firstOrNull() ?: distance) < warnDistance - Thresholds.lateBandM,
            distanceMetres = distance,
            crossTrackMetres = m.projection.lateralMetres,
        )
        val kept = earlier.toMutableList()
        kept.add(distance)
        if (kept.size > 8) kept.removeAt(1)
        return RoadMatch(approach, RoadHistory(m.polylineIndex, along, fix.timestamp, kept))
    }
}
