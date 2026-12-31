// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Engine/StretchTracker.swift.
// Two gates plus an inside state per stretch: entry at a gate or between the gates, remaining, average speed, the
// four exits (design 2.5). Without a matched road the chord estimates progress. The ledger restores a stretch
// after a relaunch so the driver still hears "Fin de tramo" at the far gate.

package io.github.geiserx.radares.core.engine

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.health.StretchExitReason
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.core.secondsSince
import io.github.geiserx.radares.core.roads.RoadGeometry
import java.time.Instant
import kotlin.math.abs
import kotlin.math.max

class StretchTracker() {
    sealed class Change {
        /// The point rule held at the near gate and the course points into the stretch, or the car joined the stretch
        /// between its gates (`remainingMetres` set). `VISUAL` means an OSM bearing on an average-speed section
        /// disagreed with the course: shown, not spoken, and not entered.
        data class Entered(val radar: Radar, val gate: Coordinate, val approach: Approach, val level: Level, val remainingMetres: Double?) : Change()
        data class Exited(val radar: Radar, val reason: StretchExitReason) : Change()
    }

    var inside: DriveSnapshot.StretchState? = null
        private set

    /// Distances to the nearer gate of each candidate line on earlier fixes, oldest first (first kept, tail bounded).
    private var histories: MutableMap<String, List<Double>> = mutableMapOf()
    /// Consecutive fixes on which each candidate line qualified for a mid-stretch join.
    private var midJoinRuns: MutableMap<String, Int> = mutableMapOf()
    private var farGate: Coordinate? = null
    private var straightChord: Double = 0.0
    private var entrySpeedMps: Double? = null
    private var pathMetres: Double = 0.0
    private var lastCoordinate: Coordinate? = null
    /// Restored from the ledger: the path before the relaunch is unknown until the first fix estimates it.
    private var pathUnknown = false
    private var roads: RoadGeometry? = null
    private val gateHistories = mutableMapOf<Pair<String, Boolean>, RoadHistory>()
    private var lastOnLine: RoadHistory? = null
    private var lineMisses = 0
    private var lineMatchedOnce = false

    private fun resetMatches() {
        gateHistories.clear()
        lastOnLine = null
        lineMisses = 0
        lineMatchedOnce = false
    }

    /// Resume the stretch the car was inside when the process died (the ledger's `stretch`).
    constructor(resuming: DriveSnapshot.StretchState?) : this() {
        val state = resuming ?: return
        if (!state.radar.isLine) return
        val end = state.radar.end ?: return
        inside = state
        val far = if (state.entryGate == end) state.radar.start else end
        farGate = far
        straightChord = Geo.distance(state.entryGate, far)
        entrySpeedMps = state.entrySpeedMps
        pathUnknown = true
    }

    /// One fix. `candidates` are the lines the engine allows to enter (alertable, not fired or cooling down).
    /// `fullOnly` names the candidates already shown for the opposite flow: they may only be entered, not shown again.
    fun ingest(
        fix: Fix,
        courseDegrees: Double?,
        warnDistance: Double,
        speedMps: Double?,
        candidates: List<Radar>,
        now: Instant,
        fullOnly: Set<String> = emptySet(),
        roads: RoadGeometry? = null,
    ): Change? {
        if (roads !== this.roads) {
            this.roads = roads
            resetMatches()
            midJoinRuns.clear()
        }
        // Keep the gate distances for every candidate line, inside or not.
        val seen = mutableSetOf<String>()
        val previous = mutableMapOf<String, List<Double>>()
        for (radar in candidates) {
            if (!radar.isLine) continue
            seen.add(radar.id)
            val d = RadarStore.gateDistance(fix.coordinate, radar)
            previous[radar.id] = histories[radar.id] ?: emptyList()
            val h = (histories[radar.id] ?: emptyList()).toMutableList()
            h.add(d)
            if (h.size > 8) h.removeAt(1)
            histories[radar.id] = h
        }
        histories = histories.filterKeys { it in seen }.toMutableMap()
        midJoinRuns = midJoinRuns.filterKeys { it in seen }.toMutableMap()

        val current = inside
        val far0 = farGate
        if (current != null && far0 != null) {
            var state = current
            val along = Geo.projection(fix.coordinate, state.entryGate, far0)
            val line = roads?.line(state.radar.id)
            val forward = state.entryGate == state.radar.start
            val match = line?.let {
                RoadApproach.match(listOf(it), fix.coordinate, courseDegrees, fix.horizontalAccuracy,
                    forward, !forward, lastOnLine, now, speedMps ?: fix.speed)
            }
            val progress = if (line != null && match != null) {
                val at = match.projection.alongMetres
                lastOnLine = RoadHistory(0, at, now)
                lineMisses = 0
                lineMatchedOnce = true
                if (forward) at else line.length - at
            } else {
                lastOnLine = null
                if (line != null && fix.horizontalAccuracy <= Thresholds.stretchPolylineLossMaxAccuracyM) lineMisses++
                null
            }
            if (pathUnknown) {
                val entry = state.entryCoordinate
                pathMetres = if (line != null && progress != null && entry != null) {
                    // A pre-gate approach can project onto a later leg of a winding road.
                    val projection = line.project(entry)
                    val entryProgress = if (forward) projection.alongMetres else line.length - projection.alongMetres
                    val onLine = projection.lateralMetres <= RoadApproach.lateralLimit(Thresholds.stretchPolylineLossMaxAccuracyM)
                    if (onLine && entryProgress > 0.0) max(0.0, progress - entryProgress)
                    else Geo.distance(entry, state.entryGate) + progress
                } else {
                    entry?.let { Geo.distance(it, fix.coordinate) } ?: along
                }
                pathUnknown = false
            } else {
                lastCoordinate?.let { pathMetres += Geo.distance(it, fix.coordinate) }
            }
            lastCoordinate = fix.coordinate
            // A brief loss of GPS holds the previous figure. A later match resumes road progress.
            if (line != null && progress != null) {
                state = state.copy(remainingMetres = max(0.0, line.length - progress))
            } else if (!lineMatchedOnce || lineMisses >= Thresholds.stretchPolylineLossFixes) {
                state = state.copy(remainingMetres = max(0.0, straightChord - along))
            }
            val elapsed = now.secondsSince(state.enteredAt)
            if (state.radar.role == Role.AVERAGE_SPEED_SECTION && elapsed > 0) {
                state = state.copy(avgKmh = pathMetres / elapsed * 3.6)
            }
            inside = state

            val length = max(max(state.radar.roadMetres ?: 0.0, state.radar.chordMetres ?: 0.0), max(straightChord, line?.length ?: 0.0))
            val v = entrySpeedMps
            val reason: StretchExitReason? = if (Geo.distance(fix.coordinate, far0) <= Thresholds.stretchExitGateM) {
                StretchExitReason.FAR_GATE
            } else if (Geo.distance(fix.coordinate, state.entryGate) > length + Thresholds.stretchExitSlackM) {
                StretchExitReason.DISTANCE
            } else if (v != null && v > 0 && elapsed > Thresholds.stretchExitTraverseFactor * (length / v)) {
                StretchExitReason.TIME
            } else {
                null
            }
            if (reason != null) {
                val radar = state.radar
                leave()
                return Change.Exited(radar, reason)
            }
            return null
        }

        val course = courseDegrees
        if (course == null) {
            // A fix with no course cannot qualify for a join: the runs restart, three fixes means three in a row.
            midJoinRuns.clear()
            gateHistories.clear()
            return null
        }
        val ordered = candidates.filter { it.isLine }.sortedBy { RadarStore.gateDistance(fix.coordinate, it) }
        // Measure both gate approaches for every stretch before picking one. Even an out-of-range
        // match owns its gate, so the straight-line cone cannot trigger early on a bend.
        val matches = mutableMapOf<String, Pair<Boolean, Approach>>()
        val onGateRoad = mutableSetOf<String>()
        val kept = mutableSetOf<Pair<String, Boolean>>()
        for (radar in ordered) {
            val gates = roads?.gates(radar.id) ?: continue
            for ((start, parts) in listOf(true to gates.start, false to gates.end)) {
                val key = radar.id to start
                val m = RoadApproach.evaluate(parts, fix, course, speedMps, gateHistories[key], warnDistance) ?: continue
                gateHistories[key] = m.history
                kept.add(key)
                onGateRoad.add(radar.id)
                val best = matches[radar.id]?.second
                if (m.approach.level != null && (best == null || m.approach.distanceMetres < best.distanceMetres)) {
                    matches[radar.id] = start to m.approach
                }
            }
        }
        gateHistories.keys.retainAll(kept)
        for (radar in ordered) {
            val end = radar.end ?: continue
            if (radar.id in onGateRoad) {
                val (start, matched) = matches[radar.id] ?: continue
                val near = if (start) radar.start else end
                val far = if (start) end else radar.start
                val approach = matched.copy(directionMatch = allowsDirection(radar, course))
                val level = approach.level ?: continue
                if (level != Level.FULL && radar.id in fullOnly) continue
                if (level == Level.FULL) enter(radar, near, far, speedMps, fix.coordinate, now)
                return Change.Entered(radar, near, approach, level, null)
            }
            val toStart = Geo.distance(fix.coordinate, radar.start)
            val toEnd = Geo.distance(fix.coordinate, end)
            val near = if (toStart <= toEnd) radar.start else end
            val far = if (toStart <= toEnd) end else radar.start
            val approach = ApproachEvaluator.evaluate(
                gate = near,
                bearing = radar.bearing,
                bidirectional = radar.bidirectional || radar.role == Role.MOBILE_CORRIDOR,
                fix = fix,
                courseDegrees = course,
                previousDistances = previous[radar.id] ?: emptyList(),
                warnDistance = warnDistance,
            )
            val level = approach.level ?: continue
            if (level != Level.FULL && radar.id in fullOnly) continue
            if (!(Geo.angleDiff(course, Geo.bearing(near, far)) <= Thresholds.stretchEntryDeg)) continue
            if (level == Level.FULL) {
                enter(radar, near, far, speedMps, fix.coordinate, now)
            }
            return Change.Entered(radar, near, approach, level, null)
        }

        // Mid-road joins use the chord only when the sidecar has no line.
        for (radar in ordered) {
            val end = radar.end ?: continue
            val line = roads?.line(radar.id)
            val length: Double
            val along: Double
            val crossTrack: Double
            val forward: Boolean
            if (line != null) {
                val m = RoadApproach.match(listOf(line), fix.coordinate, course, fix.horizontalAccuracy, backward = true)
                if (m == null) {
                    midJoinRuns.remove(radar.id)
                    continue
                }
                length = line.length
                along = m.projection.alongMetres
                crossTrack = m.projection.lateralMetres
                forward = m.forward
            } else {
                length = Geo.distance(radar.start, end)
                val bearing = Geo.bearing(radar.start, end)
                along = Geo.alongChord(fix.coordinate, radar.start, end)
                crossTrack = abs(Geo.crossTrack(fix.coordinate, radar.start, bearing))
                forward = Geo.angleDiff(course, bearing) <= Thresholds.stretchEntryDeg
                val backward = Geo.angleDiff(course, Geo.normalize(bearing + 180)) <= Thresholds.stretchEntryDeg
                if ((!forward && !backward) || crossTrack > Thresholds.stretchMidJoinCrossTrackM) {
                    midJoinRuns.remove(radar.id)
                    continue
                }
            }
            val margin = Thresholds.stretchExitGateM
            if (along <= margin || along >= length - margin || !allowsDirection(radar, course)) {
                midJoinRuns.remove(radar.id)
                continue
            }
            val run = (midJoinRuns[radar.id] ?: 0) + 1
            midJoinRuns[radar.id] = run
            if (run < Thresholds.stretchMidJoinFixes) continue
            val entryGate = if (forward) radar.start else end
            val far = if (forward) end else radar.start
            val remaining = if (forward) length - along else along
            enter(radar, entryGate, far, speedMps, fix.coordinate, now)
            inside = inside?.copy(remainingMetres = remaining)
            if (line != null) {
                lastOnLine = RoadHistory(0, along, now)
                lineMatchedOnce = true
            }
            midJoinRuns = mutableMapOf()
            val approach = Approach(ahead = true, closing = true, inRange = true, directionMatch = true, late = false, distanceMetres = remaining, crossTrackMetres = crossTrack)
            return Change.Entered(radar, entryGate, approach, Level.FULL, remaining)
        }
        return null
    }

    private fun allowsDirection(radar: Radar, course: Double): Boolean =
        radar.bidirectional || radar.role == Role.MOBILE_CORRIDOR || radar.bearing == null ||
            ApproachEvaluator.matchesDirection(Geo.angleDiff(course, radar.bearing))

    /// Drive end: the inside state is dropped silently.
    fun endDrive(): Change? {
        midJoinRuns.clear()
        val state = inside ?: return null
        leave()
        return Change.Exited(state.radar, StretchExitReason.DRIVE_END)
    }

    private fun enter(radar: Radar, near: Coordinate, far: Coordinate, speedMps: Double?, coordinate: Coordinate, now: Instant) {
        straightChord = Geo.distance(near, far)
        farGate = far
        entrySpeedMps = speedMps
        pathMetres = 0.0
        pathUnknown = false
        lastCoordinate = coordinate
        resetMatches()
        inside = DriveSnapshot.StretchState(
            radar = radar, enteredAt = now, entryGate = near, remainingMetres = roads?.line(radar.id)?.length ?: straightChord, avgKmh = null,
            entrySpeedMps = speedMps, entryCoordinate = coordinate,
        )
    }

    private fun leave() {
        resetMatches()
        inside = null
        farGate = null
        entrySpeedMps = null
        pathMetres = 0.0
        pathUnknown = false
        lastCoordinate = null
    }
}
