// SPDX-License-Identifier: GPL-3.0-or-later
//
// Which radars the map draws and what its card says in each state.

package io.github.geiserx.radares.ui

import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.engine.DrivePhase
import io.github.geiserx.radares.core.engine.DriveSnapshot
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.drive.LocationAccess
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.time.Instant
import java.util.Locale

class MapRulesTest {
    private val now = Instant.parse("2026-12-24T10:00:00Z")
    private val es = Locale.forLanguageTag("es-ES")
    private val me = Coordinate(41.0, -1.0)

    private fun radar(id: String, lat: Double, lon: Double = -1.0, kind: Kind = Kind.FIXED, end: Coordinate? = null) = Radar(
        id = id, kind = kind, role = Role.POINT, start = Coordinate(lat, lon), end = end, name = "radar $id", road = "N-232",
        maxspeed = 90, source = "dgt", attribution = "DGT",
    )

    /** An announcement that ended yesterday. */
    private fun expired(id: String, lat: Double) = radar(id, lat, kind = Kind.MOBILE_ANNOUNCED).copy(
        validFrom = Instant.parse("2026-12-20T23:00:00Z"), validTo = Instant.parse("2026-12-22T23:00:00Z"),
    )

    private fun card(
        access: LocationAccess = LocationAccess.READY, drive: DriveSnapshot? = null, me: Coordinate? = this.me, store: RadarStore? = RadarStore(emptyList()),
    ) = mapCard(access, drive, me, store, now, es)

    private val watching = DriveSnapshot.empty(now, es)

    @Test
    fun theIdleCardShowsTheNearestRadarThatCanWarn() {
        val store = RadarStore(listOf(radar("far", 41.03), expired("over", 41.001), radar("near", 41.01), radar("note", 41.002, kind = Kind.REPORTED)))
        val card = card(store = store) as MapCard.Nearest
        assertEquals(false, card.driving)
        assertEquals(1110, card.content.distanceMetres)
        assertEquals(90, card.content.limit)
        assertTrue(card.content.subtitle.contains("N-232"), card.content.subtitle)
    }

    @Test
    fun eachReasonForNoRadarHasItsOwnCard() {
        val store = RadarStore(listOf(radar("6km", 41.054)))
        assertEquals(MapCard.NoPermission, card(LocationAccess.NO_PERMISSION, me = null))
        assertEquals(MapCard.LocationOff, card(LocationAccess.SERVICES_OFF))
        assertEquals(MapCard.Locating, card(me = null))
        assertEquals(MapCard.LoadingRadars, card(store = null))
        assertEquals(MapCard.NoneNearby(driving = false), card(store = store))
    }

    @Test
    fun aDriveWithNothingAheadShowsTheNearestAndSaysItIsWatching() {
        assertEquals(MapCard.NoneNearby(driving = true), card(drive = watching))
        assertEquals(true, (card(drive = watching, store = RadarStore(listOf(radar("near", 41.01)))) as MapCard.Nearest).driving)
    }

    @Test
    fun theEnginesWarningWinsOverTheNearest() {
        val content = DriveContent(DrivePhase.ALERT, "camera.fill", "Radar fijo", "A-2", distanceMetres = 500, updatedAt = now)
        assertEquals(MapCard.Drive(content), card(drive = watching.copy(content = content), store = RadarStore(listOf(radar("near", 41.001)))))
    }

    private val box = MapBox(south = 40.9, north = 41.1, west = -1.1, east = -0.9)

    @Test
    fun theMapDrawsWhatIsInViewAndNotOver() {
        val store = RadarStore(
            listOf(
                radar("in", 41.0), radar("north", 41.2), radar("east", 41.0, -0.8), expired("over", 41.0),
                radar("off", 41.0).copy(active = false), radar("note", 41.0, kind = Kind.REPORTED),
                radar("across", 40.8, kind = Kind.STRETCH, end = Coordinate(41.2, -1.0)),
            ),
        )
        assertEquals(listOf("in", "note", "across"), visibleRadars(store, box, now).map { it.id })
    }

    /** The map lies still over an announcement for tomorrow: midnight in Madrid (23:00 UTC) draws it, midnight UTC does not. */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun aNewDayInMadridDrawsTheAnnouncementThatStartsWithIt() = runTest {
        val opened = Instant.parse("2026-12-24T22:30:00Z")
        val clock = { opened.plusMillis(currentTime) }
        val store = RadarStore(
            listOf(radar("tomorrow", 41.0, kind = Kind.MOBILE_ANNOUNCED).copy(validFrom = Instant.parse("2026-12-24T23:00:00Z"), validTo = Instant.parse("2026-12-24T23:00:00Z"))),
        )
        val drawn = madridDays(clock).map { currentTime / 60_000 to visibleRadars(store, box, clock()).map { r -> r.id } }.take(3).toList()
        assertEquals(listOf(0L to emptyList(), 30L to listOf("tomorrow"), (30L + 24 * 60) to emptyList<String>()), drawn)
    }

    @Test
    fun zoomedOutTheMarkersAreCappedAndStillCoverTheMap() {
        val spain = MapBox(south = 36.0, north = 44.0, west = -9.0, east = 3.0)
        val store = RadarStore((0 until 80 * 80).map { radar("r$it", 36.0 + (it / 80) * 0.1, -9.0 + (it % 80) * 0.15) })
        val drawn = visibleRadars(store, spain, now)
        assertTrue(drawn.size in 50..MAX_MARKERS, "${drawn.size}")
        for (south in listOf(true, false)) for (west in listOf(true, false)) {
            assertTrue(drawn.any { (it.start.latitude < 40) == south && (it.start.longitude < -3) == west })
        }
        // A small pan keeps the same markers, apart from the edges.
        val panned = visibleRadars(store, MapBox(36.05, 44.05, -8.95, 3.05), now)
        assertTrue(panned.count { it in drawn } > drawn.size * 3 / 4, "${panned.count { it in drawn }} of ${drawn.size}")
    }
}
