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
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.phrasing.Phrasing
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
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/** The visible part of the map, in degrees. */
data class MapBox(val south: Double, val north: Double, val west: Double, val east: Double)

/** More markers than this are neither readable nor smooth to pan. */
const val MAX_MARKERS = 250

/** Cells across the visible box once it holds too many radars: 15 x 15 at most, under MAX_MARKERS. */
private const val CELLS = 14

/**
 * The radars to draw in `box` at `now`: the ones that can warn, plus the unconfirmed reports (grey, never warned). An
 * expired or inactive radar is not drawn. A stretch counts when its own box touches the visible one. Zoomed out over
 * too many, one radar per grid cell stays; the grid is fixed to the ground, so panning does not reshuffle them.
 */
fun visibleRadars(store: RadarStore, box: MapBox, now: Instant): List<Radar> {
    val inside = store.all.filter { r ->
        val end = r.end ?: r.start
        max(r.start.latitude, end.latitude) >= box.south && min(r.start.latitude, end.latitude) <= box.north &&
            max(r.start.longitude, end.longitude) >= box.west && min(r.start.longitude, end.longitude) <= box.east &&
            (r.isAlertable(now) || (r.active && r.kind == Kind.REPORTED))
    }
    if (inside.size <= MAX_MARKERS) return inside
    val latStep = cellSize(box.north - box.south)
    val lonStep = cellSize(box.east - box.west)
    return inside.distinctBy { r ->
        // A stretch that starts outside counts in the edge cell, so the cells stay bounded.
        floor(r.start.latitude.coerceIn(box.south, box.north) / latStep) to
            floor(r.start.longitude.coerceIn(box.west, box.east) / lonStep)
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

    /** The nearest radar that can warn, within Thresholds.mapRadiusM. */
    data class Nearest(val content: DriveContent, val driving: Boolean) : MapCard
    data class NoneNearby(val driving: Boolean) : MapCard
    data object NoPermission : MapCard
    data object LocationOff : MapCard
    data object Locating : MapCard
    data object LoadingRadars : MapCard
}

/** `drive` is null when no drive runs; `me` is the newest position, null until there is one. */
fun mapCard(access: LocationAccess, drive: DriveSnapshot?, me: Coordinate?, store: RadarStore?, now: Instant, locale: Locale): MapCard {
    val content = drive?.content
    if (content != null && (content.phase != DrivePhase.WATCHING || content.distanceMetres != null)) return MapCard.Drive(content)
    if (access == LocationAccess.NO_PERMISSION) return MapCard.NoPermission
    if (access == LocationAccess.SERVICES_OFF) return MapCard.LocationOff
    if (me == null) return MapCard.Locating
    if (store == null) return MapCard.LoadingRadars
    val nearest = store.candidates(me, Thresholds.mapRadiusM, now).firstOrNull() ?: return MapCard.NoneNearby(driving = drive != null)
    return MapCard.Nearest(
        DriveContent(
            phase = DrivePhase.WATCHING,
            kindSymbol = "",
            title = Phrasing.kindTitle(nearest, locale),
            subtitle = Phrasing.subtitle(nearest, locale),
            distanceMetres = (RadarStore.distance(me, nearest) / 10).roundToInt() * 10,
            limit = nearest.maxspeed,
            updatedAt = now,
        ),
        driving = drive != null,
    )
}
