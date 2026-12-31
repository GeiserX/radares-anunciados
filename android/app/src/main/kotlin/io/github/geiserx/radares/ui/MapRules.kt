// SPDX-License-Identifier: GPL-3.0-or-later
//
// What the map shows, without any Android type: which radars are drawn in the visible part of the map, and what the
// card under it says.

package io.github.geiserx.radares.ui

import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.engine.DrivePhase
import io.github.geiserx.radares.core.engine.DriveSnapshot
import io.github.geiserx.radares.core.feed.FeedDecoder
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.feed.isAlertable
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.core.phrasing.Phrasing
import io.github.geiserx.radares.core.roads.Polyline
import io.github.geiserx.radares.core.roads.RoadGeometry
import io.github.geiserx.radares.drive.LocationAccess
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow
import java.time.Instant
import java.time.LocalDate
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.roundToInt

/** The visible part of the map, in degrees. */
data class MapBox(val south: Double, val north: Double, val west: Double, val east: Double)

/** More markers than this are neither readable nor smooth to pan. */
const val MAX_MARKERS = 250

/** Cells across the visible box once it holds too many radars: 15 x 15 at most, under MAX_MARKERS. */
private const val CELLS = 14

/** Zoomed out further than this the corridors' lines cover the map: only their markers stay. */
const val CORRIDOR_LINE_ZOOM = 10.5

/** Each part is a separate stroke. A stretch without a known road has only a marker. */
data class MapItem(val radar: Radar, val lines: List<List<Coordinate>> = emptyList()) {
    val isStreet: Boolean get() = lines.isNotEmpty() && radar.kind == Kind.MOBILE_ANNOUNCED
    val isCorridor: Boolean get() = lines.isNotEmpty() && radar.role == Role.MOBILE_CORRIDOR

    val at: Coordinate by lazy {
        when {
            isStreet && radar.hasStreetLines -> radar.streetLines.maxBy { it.length }.let { it.coordinate(it.length / 2) }
            isCorridor -> Polyline.midpoint(lines.single())
            else -> radar.start
        }
    }
}

/** How an item's line is drawn. `dashDp` is the drawn and the empty length; `ends`: a dark casing and a dot at the far end. */
data class LineStyle(val color: Int, val alpha: Int, val widthDp: Float, val dashDp: List<Float>? = null, val ends: Boolean = false)

/** Null without a line. The section between two cameras stands out; where a radar only may be is a hint. */
fun lineStyle(item: MapItem): LineStyle? = when {
    item.lines.isEmpty() -> null
    item.isStreet -> LineStyle(0xFF0A84FF.toInt(), alpha = 115, widthDp = 2.5f, dashDp = listOf(4f, 6f))
    item.isCorridor -> LineStyle(0xFFFF9F0A.toInt(), alpha = 115, widthDp = 2.5f, dashDp = listOf(10f, 6f))
    else -> LineStyle(0xFFFF9F0A.toInt(), alpha = 217, widthDp = 3.5f, ends = true)
}

/** Group before clipping to the viewport so panning never shifts a street marker. */
private fun announcedStreets(radars: List<Radar>): Map<String, MapItem?> {
    val result = HashMap<String, MapItem?>()
    fun add(street: List<Radar>) {
        val exact = street.firstOrNull { it.hasStreetLines }
        if (street.size == 1 && exact == null) return
        street.forEach { result[it.id] = null }
        if (exact != null) {
            result[exact.id] = MapItem(exact, exact.streetLines.map { it.vertices })
        } else {
            val centre = Coordinate(street.map { it.start.latitude }.average(), street.map { it.start.longitude }.average())
            val middle = street.minBy { Geo.distance(it.start, centre) }
            result[middle.id] = MapItem(middle, listOf(inOrder(street.map { it.start }, centre)))
        }
    }

    val announced = radars.filter { it.kind == Kind.MOBILE_ANNOUNCED }
    announced.filter { it.street != null }.groupBy { it.street }.values.forEach(::add)
    announced.filter { it.street == null && it.hasStreetLines }.forEach { add(listOf(it)) }
    announced.filter { it.street == null && !it.hasStreetLines }
        .groupBy { Triple(it.source, it.name, it.validFrom) }.values
        .filter { it.size > 1 }
        .forEach { points ->
            val rest = points.toMutableList()
            while (rest.isNotEmpty()) {
                val street = mutableListOf(rest.removeAt(0))
                var next = 0
                while (next < street.size) {
                    val from = street[next++].start
                    val (near, far) = rest.partition { Geo.distance(from, it.start) <= Thresholds.announcedStreetLinkM }
                    street += near
                    rest.clear()
                    rest += far
                }
                add(street)
            }
        }
    return result
}

/** The points of a street from one end to the other: the farthest from the middle first, then always the nearest left. */
private fun inOrder(points: List<Coordinate>, centre: Coordinate): List<Coordinate> {
    val rest = points.toMutableList()
    val line = mutableListOf(rest.maxBy { Geo.distance(it, centre) })
    rest.remove(line.first())
    while (rest.isNotEmpty()) line += rest.minBy { Geo.distance(it, line.last()) }.also(rest::remove)
    return line
}

/**
 * The radars to draw in `box` at `now`: the ones that can warn, plus the unconfirmed reports (grey, never warned). An
 * expired or inactive radar is not drawn. An announced street of several points is one item. `roadLine` gives the
 * road under a stretch, null when it is not known. A stretch or a street counts when its line's box touches the
 * visible one. Zoomed out over too many, one radar per grid cell stays; the grid is fixed to the ground, so panning
 * does not reshuffle them.
 */
fun visibleItems(store: RadarStore, box: MapBox, now: Instant, roadLine: (String) -> List<Coordinate>? = { null }): List<MapItem> {
    val shown = store.all.filter { it.isAlertable(now) || (it.active && it.kind == Kind.REPORTED) }
    val streets = announcedStreets(shown)
    val inside = shown.mapNotNull { r ->
        val item = if (r.id in streets) streets[r.id] ?: return@mapNotNull null
            else MapItem(r, if (r.isLine) listOfNotNull(roadLine(r.id)) else emptyList())
        item.takeIf {
            if (item.lines.isEmpty()) r.start.latitude in box.south..box.north && r.start.longitude in box.west..box.east
            else item.lines.any { points ->
                points.maxOf { it.latitude } >= box.south && points.minOf { it.latitude } <= box.north &&
                    points.maxOf { it.longitude } >= box.west && points.minOf { it.longitude } <= box.east
            }
        }
    }
    if (inside.size <= MAX_MARKERS) return inside
    val latStep = cellSize(box.north - box.south)
    val lonStep = cellSize(box.east - box.west)
    return inside.distinctBy {
        // A stretch with its marker outside counts in the edge cell, so the cells stay bounded.
        floor(it.at.latitude.coerceIn(box.south, box.north) / latStep) to
            floor(it.at.longitude.coerceIn(box.west, box.east) / lonStep)
    }
}

/**
 * The Europe/Madrid calendar day, and each new one: announcements start and end with it. Read once a minute rather than
 * slept until midnight, because a delay does not count the time the phone sleeps.
 */
fun madridDays(clock: () -> Instant = Instant::now): Flow<LocalDate> = flow {
    while (true) {
        emit(FeedDecoder.madridDay(clock()))
        delay(60_000)
    }
}.distinctUntilChanged()

/** A power of two, so the grid changes only when the zoom does. */
private fun cellSize(span: Double): Double = 2.0.pow(ceil(log2(max(span, 1e-6) / CELLS)))

/** The card under the map. */
sealed interface MapCard {
    /** What the engine is warning about, or its pause. */
    data class Drive(val content: DriveContent) : MapCard

    /** The nearest radar that can warn, within Thresholds.mapRadiusM. `lastKnown`: of where the phone was, not of where it is. */
    data class Nearest(val content: DriveContent, val driving: Boolean, val lastKnown: Boolean = false) : MapCard
    data class NoneNearby(val driving: Boolean, val lastKnown: Boolean = false) : MapCard
    data object NoPermission : MapCard
    data object LocationOff : MapCard
    data object Locating : MapCard

    /** Still no position after LOCATING_TIMEOUT_MILLIS, and none from before. */
    data object NoSignal : MapCard
    data object LoadingRadars : MapCard
}

/** This long without a position is no longer "finding it". */
const val LOCATING_TIMEOUT_MILLIS = 20_000L

/**
 * `drive` is null when no drive runs; `me` is the newest position, null until there is one. Until then the card answers
 * for `lastKnown`, where the phone was last, and says so.
 */
fun mapCard(
    access: LocationAccess, drive: DriveSnapshot?, me: Coordinate?, store: RadarStore?, now: Instant, locale: Locale,
    lastKnown: Coordinate? = null, locatingTimedOut: Boolean = false, roads: RoadGeometry? = null,
): MapCard {
    val content = drive?.content
    if (content != null && (content.phase != DrivePhase.WATCHING || content.distanceMetres != null)) return MapCard.Drive(content)
    if (access == LocationAccess.NO_PERMISSION) return MapCard.NoPermission
    if (access == LocationAccess.SERVICES_OFF) return MapCard.LocationOff
    val around = me ?: lastKnown ?: return if (locatingTimedOut) MapCard.NoSignal else MapCard.Locating
    if (store == null) return MapCard.LoadingRadars
    val nearest = store.candidates(around, Thresholds.mapRadiusM, now, roads).firstOrNull()
        ?: return MapCard.NoneNearby(driving = drive != null, lastKnown = me == null)
    return MapCard.Nearest(
        DriveContent(
            phase = DrivePhase.WATCHING,
            kindSymbol = "",
            title = Phrasing.kindTitle(nearest, locale),
            subtitle = Phrasing.subtitle(nearest, locale),
            distanceMetres = (RadarStore.distance(around, nearest, roads) / 10).roundToInt() * 10,
            limit = nearest.maxspeed,
            updatedAt = now,
        ),
        driving = drive != null,
        lastKnown = me == null,
    )
}
