// SPDX-License-Identifier: GPL-3.0-or-later
// Port of Sources/RadaresCore/Engine/AlertEngine.swift.
// ingest(fix) -> List<AlertEvent>: candidates, course, warn distance, approach, pass state, stretches, pacing (design 2).
// Pure given the store: no I/O. The fix timestamps are the clock while driving (so a route vector replays hours in
// milliseconds); `now` is only read where no fix is involved (endDrive, the passed card's 4 s). Its default is the
// wall clock, exactly as AlertEngine.swift defaults to Date.init.
// The owner (the drive service) persists `ledger` on warn, passed, stretch entry and exit and drive end; the ledger
// carries the stretch the car is inside, so an engine rebuilt after a relaunch resumes it.

package io.github.geiserx.radares.core.engine

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.feed.isAlertable
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.DirectionConfidence
import io.github.geiserx.radares.core.roads.RoadGeometry
import io.github.geiserx.radares.core.health.StretchExitReason
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.core.phrasing.Phrasing
import io.github.geiserx.radares.core.roundHalfAway
import io.github.geiserx.radares.core.secondsSince
import java.time.Instant
import java.util.Locale
import kotlin.math.max
import kotlin.math.min

class AlertEngine(
    private var store: RadarStore,
    ledger: PassLedger,
    private var roads: RoadGeometry? = null,
    private val now: () -> Instant = Instant::now,
    private val locale: Locale = Locale.getDefault(),
) {
    private val passes = PassTracker(ledger)
    private val stretches: StretchTracker
    private var previousFix: Fix? = null
    /// The fixes of the baseline window (`courseWindow`), oldest first: the baseline of a derived course.
    private var recentFixes: MutableList<Fix> = mutableListOf()
    /// Derives the speed of a fix the platform gave none for.
    private var speedEstimator = SpeedEstimator()
    /// Last valid speeds, oldest first, at most Thresholds.speedMedianFixes.
    private var speeds: MutableList<Double> = mutableListOf()
    /// Distances to each point candidate on earlier fixes since it entered the band (first kept, tail bounded).
    private var histories: MutableMap<String, List<Double>> = mutableMapOf()
    /// Fired points not yet passed: the minimum seen and the run of increases after it.
    private var passing: MutableMap<String, PassWatch> = mutableMapOf()
    private val roadHistories = mutableMapOf<String, RoadHistory>()
    private val offRoadRuns = mutableMapOf<String, Int>()
    private val sinceRoadMatch = mutableMapOf<String, Int>()
    private val streetMisses = mutableMapOf<String, Int>()
    private var lastSpokenAt: Instant? = null
    private var lastPassed: Pair<Radar, Instant>? = null
    private var current: DriveSnapshot

    /// Why the last stretch was left, for the log row the drive service writes.
    var lastStretchExitReason: StretchExitReason? = null
        private set

    private data class PassWatch(
        val minDistance: Double,
        val lastDistance: Double,
        val increases: Int = 0,
        val opposite: Boolean,
    )

    init {
        // The stretch the previous process was inside, while its pass is still open (design 2.5, relaunch).
        val resumed = ledger.stretch?.let { state -> if (ledger.entry(state.radar.id)?.passedAt == null) state else null }
        stretches = StretchTracker(resumed)
        var c = DriveSnapshot.empty(now(), locale)
        val state = stretches.inside
        if (state != null) {
            // The card is the stretch's from the start, not "Sin radares cerca" until the first fix after the relaunch.
            c = c.copy(stretch = state, next = state.radar, distanceMetres = state.remainingMetres)
            current = c
            current = c.copy(content = stretchContent(null, now()))
        } else {
            current = c
        }
    }

    /// The pass ledger plus the stretch the car is inside: what the owner persists.
    val ledger: PassLedger get() = passes.ledger.copy(stretch = stretches.inside)

    val snapshot: DriveSnapshot
        get() {
            var s = current
            val passed = lastPassed
            if (s.content.phase == DrivePhase.PASSED && passed != null && now().secondsSince(passed.second) >= Thresholds.passedCardSeconds) {
                val t = now()
                s = s.copy(content = if (stretches.inside != null) stretchContent(s.speedMps, t) else DriveContent.watching(t, locale))
            }
            return s
        }

    /// A fresh feed mid-drive: the radars change, what already fired, the stretch the car is inside and the approach
    /// histories stay, so nothing is said twice. A fired radar the new feed no longer has is
    /// closed here, because no later fix can see it pass: its `Passed` event is returned, with no sentence and no
    /// "Radar superado" card, so the surfaces take its notification down.
    fun replace(store: RadarStore, roads: RoadGeometry? = this.roads): List<AlertEvent> {
        if (store === this.store && roads === this.roads) return emptyList()
        val old = this.store
        this.store = store
        if (roads !== this.roads) {
            roadHistories.clear()
            offRoadRuns.clear()
            sinceRoadMatch.clear()
            this.roads = roads
        }
        val t = previousFix?.timestamp ?: now()
        val events = moveToStreets(previousFix, t)
        for (entry in passes.ledger.entries) {
            val id = entry.id
            if (store.passRadar(id, t) != null || stretches.inside?.radar?.id == id) continue
            // Optional lines disappeared. Even a street already in cooldown can return as several points.
            val circles = old.streetMembers(id).mapNotNull { member ->
                store.radar(member.id)?.takeIf { it.kind == Kind.MOBILE_ANNOUNCED && it.passId == it.id }?.id
            }
            if (circles.isNotEmpty()) passes.move(entry, circles, close = true, now = t)
            else passes.markPassed(id, t)
            passing.remove(id)
            streetMisses.remove(id)
            if (entry.passedAt != null || entry.hidden) continue
            val radar = old.passRadar(id, t) ?: continue
            events.add(AlertEvent(AlertEvent.Kind.Passed, radar, content = DriveContent.watching(t, locale),
                notificationIds = entry.notificationIds))
        }
        return events
    }

    /// Retire point notifications under their original tags. Only a car already on the street can leave it.
    private fun moveToStreets(fix: Fix?, t: Instant): MutableList<AlertEvent> {
        val events = mutableListOf<AlertEvent>()
        for (entry in passes.ledger.entries) {
            val radar = store.radar(entry.id) ?: continue
            if (radar.passId == entry.id) continue
            val onStreet = fix != null && RoadApproach.minLateral(radar.streetLines, fix.coordinate) <=
                RoadApproach.lateralLimit(fix.horizontalAccuracy)
            passes.move(entry, listOf(radar.passId), close = !onStreet, now = t)
            passing.remove(entry.id)
            if (entry.passedAt != null || entry.hidden) continue
            events.add(AlertEvent(AlertEvent.Kind.Passed, radar.copy(streetLines = emptyList()),
                content = DriveContent.watching(t, locale), notificationIds = entry.notificationIds))
        }
        return events
    }

    // Ingest

    private enum class Fire { NORMAL, HELD, HIDDEN, UPGRADE }

    private data class Firing(val radar: Radar, val approach: Approach, val fire: Fire)

    fun ingest(fix: Fix): List<AlertEvent> {
        val t = fix.timestamp
        // A restored ledger can predate the street geometry. The first fix decides whether the pass stays open.
        val events = if (previousFix == null) moveToStreets(fix, t) else mutableListOf()

        val window = courseWindow(previousFix?.let { t.secondsSince(it.timestamp) })
        recentFixes.removeAll { t.secondsSince(it.timestamp) > window }
        val course = courseInUse(fix)
        recentFixes.add(fix)
        previousFix = fix

        speedEstimator.speed(fix)?.let {
            speeds.add(it)
            if (speeds.size > Thresholds.speedMedianFixes) speeds = speeds.takeLast(Thresholds.speedMedianFixes).toMutableList()
        }
        val median = WarnPolicy.medianSpeed(speeds)
        val warn = WarnPolicy.warnDistance(median ?: 0.0)

        val band = warn + Thresholds.candidateBandM
        val candidates = store.candidates(fix.coordinate, band, t).toMutableList()
        // Keep the gate candidates too, even when a stretch bows well away from its chord.
        roads?.let { geometry ->
            val have = candidates.mapTo(mutableSetOf()) { it.id }
            for (id in geometry.lineCandidates(fix.coordinate, band)) {
                if (id in have) continue
                val radar = store.radar(id) ?: continue
                if (radar.isLine && radar.isAlertable(t)) candidates.add(radar)
            }
        }

        // The 2 km half of the cooldown: how far the car has been from every fired radar.
        for (entry in passes.ledger.entries) {
            if (!(entry.farthestMetres < Thresholds.cooldownM)) continue
            val radar = store.passRadar(entry.id, t) ?: continue
            passes.observe(entry.id, if (radar.hasStreetLines) RadarStore.distance(fix.coordinate, radar) else RadarStore.gateDistance(fix.coordinate, radar))
        }

        // Stretches first: an entry is one event, an exit another, never both on one fix.
        // A section shown for the opposite flow may still be entered on the way back (`fullOnly`).
        val shownOpposite = candidates.filter { it.isLine && !passes.canFire(it.id, t) && passes.firedOpposite(it.id) }.map { it.id }.toSet()
        val lines = candidates.filter { it.isLine && (passes.canFire(it.id, t) || it.id in shownOpposite) }
        when (val change = stretches.ingest(fix, course, warn, median, lines, t, shownOpposite, roads)) {
            is StretchTracker.Change.Entered -> {
                val radar = change.radar
                val approach = change.approach
                if (change.level == Level.FULL) {
                    // A stretch entry is spoken whatever the pacing clock says (design 2.6).
                    passes.fire(radar.id, Level.FULL, t)
                    lastSpokenAt = t
                    val content = stretchContent(median, t)
                    val draft = AlertEvent(kind = AlertEvent.Kind.StretchEntered, radar = radar, distance = approach.distanceMetres, late = approach.late, crossTrackMetres = approach.crossTrackMetres, phrase = null, content = content)
                    val remaining = change.remainingMetres
                    val phrase = if (remaining != null) Phrasing.makeJoined(draft, remaining, locale) else Phrasing.make(draft, locale)
                    events.add(draft.copy(phrase = phrase))
                } else {
                    passes.fire(radar.id, Level.VISUAL, t, opposite = true)
                    passing[radar.id] = PassWatch(minDistance = approach.distanceMetres, lastDistance = approach.distanceMetres, opposite = true)
                    val content = radarContent(radar, DrivePhase.ALERT, approach.distanceMetres, median, true, t)
                    events.add(AlertEvent(kind = AlertEvent.Kind.Warn(Level.VISUAL), radar = radar, distance = approach.distanceMetres, late = approach.late, crossTrackMetres = approach.crossTrackMetres, phrase = null, content = content))
                }
            }
            is StretchTracker.Change.Exited -> {
                passes.markPassed(change.radar.id, t)
                lastStretchExitReason = change.reason
                val draft = AlertEvent(kind = AlertEvent.Kind.StretchExited(change.reason), radar = change.radar, content = DriveContent.watching(t, locale))
                events.add(draft.copy(phrase = if (change.reason == StretchExitReason.FAR_GATE) Phrasing.make(draft, locale) else null))
            }
            null -> {}
        }

        // Points (design 2.3): record the distance history, evaluate, arm or fire.
        val fires = mutableListOf<Firing>()
        val seen = mutableSetOf<String>()
        val matches = mutableMapOf<String, RoadMatch>()
        for (radar in candidates) {
            if (radar.isLine) continue
            if (radar.hasStreetLines) {
                if (course == null) continue
                val id = radar.passId
                val fire = when {
                    passes.canFire(id, t) -> Fire.NORMAL
                    passes.canUpgradePaced(id) -> Fire.UPGRADE
                    else -> continue
                }
                val m = RoadApproach.match(radar.streetLines, fix.coordinate, course, fix.horizontalAccuracy, backward = true) ?: continue
                // The car is already on the announced street. No fixed camera lies ahead at a known distance.
                val approach = Approach(ahead = true, closing = true, inRange = true, directionMatch = true, late = false,
                    distanceMetres = m.projection.lateralMetres, crossTrackMetres = m.projection.lateralMetres)
                fires.add(Firing(radar, approach, fire))
                continue
            }
            seen.add(radar.id)
            val previous = histories[radar.id] ?: emptyList()
            val distance = Geo.distance(fix.coordinate, radar.start)
            val h = previous.toMutableList()
            h.add(distance)
            if (h.size > 8) h.removeAt(1)
            histories[radar.id] = h

            val id = radar.id
            val parts = roads?.approaches(id)
            if (parts != null) {
                val off = fix.horizontalAccuracy <= Thresholds.roadOffMaxAccuracyM &&
                    RoadApproach.minLateral(parts, fix.coordinate) > Thresholds.roadOffLateralM
                offRoadRuns[id] = if (off) (offRoadRuns[id] ?: 0) + 1 else 0
                val match = course?.let { RoadApproach.evaluate(parts, fix, it, median, roadHistories[id], warn) }
                if (match != null) {
                    roadHistories[id] = match.history
                    matches[id] = match
                    sinceRoadMatch[id] = 0
                } else {
                    roadHistories.remove(id)
                    sinceRoadMatch[id]?.let { sinceRoadMatch[id] = it + 1 }
                }
            }
            if (course == null) continue
            val road = matches[id]?.approach
            val offRoad = parts != null && (offRoadRuns[id] ?: 0) >= Thresholds.roadOffFixes
            val recent = parts != null && (sinceRoadMatch[id] ?: Int.MAX_VALUE) < Thresholds.roadOffFixes
            val approach = road ?: ApproachEvaluator.evaluate(radar.start, radar.bearing, radar.bidirectional, fix, course, previous, warn)
            if (passes.canFire(id, t)) {
                when (approach.level) {
                    Level.FULL -> when {
                        road != null -> fires.add(Firing(radar, approach, Fire.NORMAL))
                        offRoad -> fires.add(Firing(radar, approach, Fire.HELD))
                        !recent -> fires.add(Firing(radar, approach, Fire.NORMAL))
                    }
                    Level.VISUAL -> fires.add(Firing(radar, approach,
                        if (radar.directionConfidence == DirectionConfidence.HIGH) Fire.HIDDEN else Fire.NORMAL))
                    null -> if (approach.ahead) passes.arm(id) else passes.disarm(id)
                }
            } else if (approach.level == Level.FULL) {
                if (road != null && passes.canUpgrade(id)) {
                    fires.add(Firing(radar, approach, Fire.UPGRADE))
                } else if (road != null || !(offRoad || recent)) {
                    when {
                        passes.firedOpposite(id) -> fires.add(Firing(radar, approach, Fire.NORMAL))
                        passes.canUpgradePaced(id) -> fires.add(Firing(radar, approach, Fire.UPGRADE))
                    }
                }
            }
        }
        histories.keys.retainAll(seen)
        roadHistories.keys.retainAll(seen)
        offRoadRuns.keys.retainAll(seen)
        sinceRoadMatch.keys.retainAll(seen)

        // Pacing and the combined sentence (design 2.6): one voice per fix and per 8 s; the rest are shown.
        // An upgrade the pacing would demote waits for a later fix.
        fires.sortBy { it.approach.distanceMetres }
        var spoken: Pair<Radar, Approach>? = null
        var second: Double? = null
        val fired = mutableListOf<Pair<Firing, Level>>()
        for (firing in fires) {
            val (radar, approach, fire) = firing
            var level = if (fire == Fire.HELD || fire == Fire.HIDDEN) Level.VISUAL else approach.level ?: Level.VISUAL
            var paced = false
            var namedInTheSentence = false
            if (level == Level.FULL) {
                val last = lastSpokenAt
                if (!radar.hasStreetLines && approach.distanceMetres < Thresholds.noVoiceBelowM) {
                    level = Level.VISUAL
                } else if (last != null && t.secondsSince(last) < Thresholds.pacingSeconds) {
                    level = Level.VISUAL
                    paced = true
                } else if (spoken != null) {
                    level = Level.VISUAL
                    if (second == null && !radar.hasStreetLines) {
                        second = approach.distanceMetres
                        namedInTheSentence = true
                    } else {
                        paced = true
                    }
                } else {
                    spoken = radar to approach
                }
            }
            when (fire) {
                Fire.UPGRADE -> {
                    if (level != Level.FULL) {
                        if (namedInTheSentence) passes.clearPaced(radar.passId)
                        continue
                    }
                    passes.upgrade(radar.passId)
                }
                Fire.HELD -> passes.fire(radar.passId, Level.VISUAL, t, held = true)
                Fire.HIDDEN -> passes.fire(radar.passId, Level.VISUAL, t, hidden = true, opposite = true)
                Fire.NORMAL -> passes.fire(radar.passId, level, t, opposite = !approach.directionMatch, paced = paced)
            }
            if (radar.hasStreetLines) {
                streetMisses.remove(radar.passId)
            } else {
                passing[radar.id] = PassWatch(approach.distanceMetres, approach.distanceMetres, opposite = !approach.directionMatch)
            }
            fired.add(firing to level)
        }
        if (spoken != null) lastSpokenAt = t
        for ((firing, level) in fired) {
            val (radar, approach, fire) = firing
            val opposite = !approach.directionMatch
            val content = radarContent(radar, DrivePhase.ALERT, approach.distanceMetres, median, opposite, t)
                .copy(held = fire == Fire.HELD, hidden = fire == Fire.HIDDEN)
            val draft = AlertEvent(kind = AlertEvent.Kind.Warn(level), radar = radar, distance = approach.distanceMetres, late = approach.late, crossTrackMetres = approach.crossTrackMetres, phrase = null, content = content,
                notificationIds = passes.notificationIds(radar.passId))
            val isSpoken = level == Level.FULL && spoken?.first?.passId == radar.passId
            events.add(draft.copy(phrase = if (isSpoken) Phrasing.make(draft, locale, second) else null))
        }

        // Passed (design 2.3): three increases of at least closingMinM after the minimum, the distance at least
        // max(passedMinRiseM, accuracy) above it, or under 30 m. GPS wander while stopped before the radar is no pass.
        for (id in passes.firedIds) {
            val radar = store.passRadar(id, t) ?: continue
            if (radar.isLine || fired.any { it.first.radar.passId == id }) continue
            val distance = RadarStore.distance(fix.coordinate, radar)
            if (radar.hasStreetLines) {
                val active = radar.isAlertable(t)
                if (active) {
                    val away = distance > RoadApproach.lateralLimit(fix.horizontalAccuracy)
                    val misses = if (away) (streetMisses[id] ?: 0) + 1 else 0
                    streetMisses[id] = misses
                    if (misses < Thresholds.passedFixes) continue
                }
                streetMisses.remove(id)
                passes.markPassed(id, t)
                if (passes.isHidden(id)) continue
                if (active) lastPassed = radar to t
                val content = if (active) radarContent(radar, DrivePhase.PASSED, distance, median, false, t)
                    else DriveContent.watching(t, locale)
                events.add(AlertEvent(AlertEvent.Kind.Passed, radar, distance, content = content,
                    notificationIds = passes.notificationIds(id)))
                continue
            }
            var watch = passing[id]
            if (watch == null) {
                passing[id] = PassWatch(minDistance = distance, lastDistance = distance, opposite = false)
                continue
            }
            val road = matches[id]?.approach
            var passed = road?.let { it.distanceMetres <= Thresholds.passedBelowM } ?: (distance < Thresholds.passedBelowM)
            if (!passed && road != null) {
                passing[id] = PassWatch(distance, distance, opposite = watch.opposite)
                continue
            }
            if (!passed) {
                if (distance < watch.minDistance) {
                    watch = watch.copy(minDistance = distance, increases = 0)
                } else if (distance - watch.lastDistance >= Thresholds.closingMinM) {
                    watch = watch.copy(increases = watch.increases + 1)
                    val rise = distance - watch.minDistance
                    passed = watch.increases >= Thresholds.passedFixes && rise >= max(Thresholds.passedMinRiseM, fix.horizontalAccuracy)
                } else {
                    watch = watch.copy(increases = 0)
                }
            }
            watch = watch.copy(lastDistance = distance)
            passing[id] = watch
            if (passed) {
                passes.markPassed(id, t)
                passing.remove(id)
                if (passes.isHidden(id)) continue
                lastPassed = radar to t
                val content = radarContent(radar, DrivePhase.PASSED, distance, median, false, t)
                events.add(AlertEvent(kind = AlertEvent.Kind.Passed, radar = radar, distance = distance, late = false, crossTrackMetres = null, phrase = null, content = content))
            }
        }
        val firedNow = passes.firedIds.toSet()
        passing = passing.filterKeys { it in firedNow }.toMutableMap()

        current = buildSnapshot(fix, course, median, candidates, matches, t)
        return events
    }

    fun endDrive(): List<AlertEvent> {
        val t = now()
        val events = mutableListOf<AlertEvent>()
        val change = stretches.endDrive()
        if (change is StretchTracker.Change.Exited) {
            passes.markPassed(change.radar.id, t)
            lastStretchExitReason = change.reason
            events.add(AlertEvent(kind = AlertEvent.Kind.StretchExited(change.reason), radar = change.radar, content = DriveContent.watching(t, locale)))
        }
        passes.prune(t)
        histories = mutableMapOf()
        passing = mutableMapOf()
        roadHistories.clear()
        offRoadRuns.clear()
        sinceRoadMatch.clear()
        streetMisses.clear()
        speeds = mutableListOf()
        speedEstimator = SpeedEstimator()
        previousFix = null
        recentFixes = mutableListOf()
        lastSpokenAt = null
        lastPassed = null
        current = DriveSnapshot.empty(t, locale)
        events.add(AlertEvent(kind = AlertEvent.Kind.DriveEnded, radar = null, content = DriveContent.watching(t, locale)))
        return events
    }

    // Course (design 2.3)

    /// The platform course at road speed; the platform course when the platform marked the speed invalid but the car
    /// moved at road speed since the previous fix; else the heading from the most recent fix of the
    /// baseline window at least courseFallbackMinM behind and courseMinSpeedMps away in time; else nothing.
    private fun courseInUse(fix: Fix): Double? {
        val c = fix.course
        if (c != null && (fix.speed ?: 0.0) >= Thresholds.courseMinSpeedMps) return c
        val prev = previousFix
        if (c != null && fix.speed == null && prev != null) {
            val seconds = max(1.0, fix.timestamp.secondsSince(prev.timestamp))
            if (Geo.distance(prev.coordinate, fix.coordinate) >= Thresholds.courseMinSpeedMps * seconds) return c
        }
        val baseline = recentFixes.lastOrNull {
            val seconds = fix.timestamp.secondsSince(it.timestamp)
            val floor = if (seconds > Thresholds.courseFallbackWindowSeconds) Thresholds.courseMinSpeedMps * seconds else 0.0
            Geo.distance(it.coordinate, fix.coordinate) >= max(Thresholds.courseFallbackMinM, floor)
        }
        if (baseline != null) return Geo.bearing(baseline.coordinate, fix.coordinate)
        return null
    }

    // Content

    private fun radarContent(radar: Radar, phase: DrivePhase, distance: Double?, median: Double?, opposite: Boolean, at: Instant): DriveContent {
        val en = Phrasing.isEnglish(locale)
        var title = Phrasing.kindTitle(radar, locale)
        if (phase == DrivePhase.PASSED) title = if (en) "Radar passed" else "Radar superado"
        return DriveContent(
            phase = phase,
            kindSymbol = symbol(radar),
            title = title,
            subtitle = Phrasing.subtitle(radar, locale),
            distanceMetres = distance?.let { roundHalfAway(it).toInt() },
            limit = radar.maxspeed,
            speedKmh = median?.let { roundHalfAway(it * 3.6).toInt() },
            opposite = opposite,
            updatedAt = at,
        )
    }

    /// The card inside a stretch: the remaining figure (the surfaces label it "aprox.") and, in a section, the average.
    private fun stretchContent(median: Double?, at: Instant): DriveContent {
        val state = stretches.inside ?: return DriveContent.watching(at, locale)
        return radarContent(state.radar, DrivePhase.INSIDE_STRETCH, null, median, false, at).copy(
            stretchRemainingMetres = state.remainingMetres?.let { roundHalfAway(it).toInt() },
            avgKmh = state.avgKmh?.let { roundHalfAway(it).toInt() },
        )
    }

    /// The card, in this order: a full-fired point not yet passed, the 4 s passed card, an armed point ahead, the
    /// stretch the car is inside, the nearest candidate as "cerca", nothing.
    private fun buildSnapshot(fix: Fix, course: Double?, median: Double?, candidates: List<Radar>, matches: Map<String, RoadMatch>, t: Instant): DriveSnapshot {
        fun distance(radar: Radar) = matches[radar.id]?.approach?.distanceMetres
            ?: if (radar.hasStreetLines) RadarStore.distance(fix.coordinate, radar) else RadarStore.gateDistance(fix.coordinate, radar)
        val visualIds = passes.ledger.entries.filter { it.passedAt == null && it.level == Level.VISUAL && !it.hidden }.map { it.id }.toSet()
        val visualRows = visualIds.mapNotNull { id ->
            val radar = store.passRadar(id, t) ?: return@mapNotNull null
            DriveSnapshot.VisualRow(radar, distance(radar), passing[id]?.opposite ?: false)
        }.sortedBy { it.distanceMetres }
        val s = DriveSnapshot(
            speedMps = median,
            courseDegrees = course,
            lastFix = fix,
            stretch = stretches.inside,
            visualRows = visualRows,
            content = DriveContent.watching(t, locale),
        )

        // Points only: a line's entry stays "fired" until its exit, and the stretch card below shows it.
        val fullFired = passes.ledger.entries.filter { it.passedAt == null && it.level == Level.FULL }.mapNotNull { store.passRadar(it.id, t) }.filter { !it.isLine }
        val nearestFired = fullFired.minByOrNull(::distance)
        if (nearestFired != null) {
            val d = distance(nearestFired)
            return s.copy(next = nearestFired, distanceMetres = d, content = radarContent(nearestFired, DrivePhase.ALERT, d, median, false, t))
        }
        val passed = lastPassed
        if (passed != null && t.secondsSince(passed.second) < Thresholds.passedCardSeconds) {
            return s.copy(next = passed.first, content = radarContent(passed.first, DrivePhase.PASSED, null, median, false, t))
        }
        val armed = candidates.filter { !it.isLine && passes.state(it.passId, t) == PassTracker.State.Armed }
        // The card keeps the radar it already shows while that one stays armed, so a city does not flip it.
        val keep = armed.firstOrNull { it.id == current.next?.id } ?: armed.firstOrNull()
        if (keep != null) {
            val d = distance(keep)
            return s.copy(next = keep, distanceMetres = d, content = radarContent(keep, DrivePhase.APPROACHING, d, median, false, t))
        }
        val state = stretches.inside
        if (state != null) {
            return s.copy(next = state.radar, distanceMetres = state.remainingMetres, content = stretchContent(median, t))
        }
        val nearest = candidates.firstOrNull()
        if (nearest != null) {
            val d = distance(nearest)
            val c = radarContent(nearest, DrivePhase.WATCHING, d, median, false, t).copy(subtitle = if (Phrasing.isEnglish(locale)) "nearby" else "cerca")
            return s.copy(next = nearest, distanceMetres = d, content = c)
        }
        return s.copy(content = DriveContent.watching(t, locale).copy(speedKmh = median?.let { roundHalfAway(it * 3.6).toInt() }))
    }

    companion object {
        /// How far back the baseline of a derived course may be: courseFallbackWindowSeconds at one fix a second, and
        /// courseFallbackIntervals fix intervals when they come further apart, up to courseFallbackMaxWindowSeconds.
        internal fun courseWindow(intervalSeconds: Double?): Double {
            val scaled = (intervalSeconds ?: 0.0) * Thresholds.courseFallbackIntervals
            return max(Thresholds.courseFallbackWindowSeconds, min(Thresholds.courseFallbackMaxWindowSeconds, scaled))
        }

        /// The kind symbol of the card (SF Symbol names, kept so both apps log the same token; the app maps it).
        fun symbol(radar: Radar): String = when (radar.kind) {
            Kind.FIXED -> "camera.fill"
            Kind.SECTION -> "ruler.fill"
            Kind.STRETCH -> if (radar.role == Role.MOBILE_CORRIDOR) "road.lanes" else "timer"
            Kind.MOBILE_ANNOUNCED -> "camera.badge.clock.fill"
            Kind.MOBILE_RECURRING -> "camera.badge.clock"
            Kind.TRAILER -> "truck.box.fill"
            Kind.REPORTED -> "questionmark.circle"
        }
    }
}
