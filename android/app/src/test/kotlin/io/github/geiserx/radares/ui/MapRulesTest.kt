// SPDX-License-Identifier: GPL-3.0-or-later
//
// Which radars the map draws and what its card says in each state.

package io.github.geiserx.radares.ui

import io.github.geiserx.radares.Fixtures
import io.github.geiserx.radares.core.Thresholds
import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.engine.DrivePhase
import io.github.geiserx.radares.core.engine.DriveSnapshot
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.core.roads.Polyline
import io.github.geiserx.radares.core.roads.RoadGeometry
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
        lastKnown: Coordinate? = null, timedOut: Boolean = false,
    ) = mapCard(access, drive, me, store, now, es, lastKnown, timedOut)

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
    fun withoutAPositionTheCardAnswersForTheLastKnownOneAndSaysSo() {
        val store = RadarStore(listOf(radar("near", 41.01), radar("there", 40.02)))
        val there = Coordinate(40.0, -1.0)
        val card = card(me = null, store = store, lastKnown = there) as MapCard.Nearest
        assertTrue(card.lastKnown)
        assertEquals(2220, card.content.distanceMetres)
        assertEquals(card, card(me = null, store = store, lastKnown = there, timedOut = true), "a known place is worth more than the wait")
        val live = card(store = store, lastKnown = there) as MapCard.Nearest
        assertEquals(false, live.lastKnown)
        assertEquals(1110, live.content.distanceMetres, "a live position wins")
        assertEquals(MapCard.NoneNearby(driving = false, lastKnown = true), card(me = null, lastKnown = there))
        assertEquals(MapCard.LoadingRadars, card(me = null, store = null, lastKnown = there))
        assertEquals(MapCard.NoPermission, card(LocationAccess.NO_PERMISSION, me = null, lastKnown = there))
    }

    @Test
    fun aLongWaitWithNoPlaceAtAllSaysThereIsNoSignal() {
        assertEquals(MapCard.NoSignal, card(me = null, timedOut = true))
        assertEquals(MapCard.LocationOff, card(LocationAccess.SERVICES_OFF, me = null, timedOut = true))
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
        val road = listOf(Coordinate(40.8, -1.0), Coordinate(41.0, -1.05), Coordinate(41.2, -1.0))
        assertEquals(listOf("in", "note", "across"), visibleItems(store, box, now) { id -> road.takeIf { id == "across" } }.map { it.radar.id })
        assertEquals(listOf("in", "note"), visibleItems(store, box, now).map { it.radar.id }, "its marker is outside and it has no line")
    }

    private fun stretch(id: String, role: Role) = radar(id, 41.0, kind = Kind.STRETCH, end = Coordinate(41.05, -1.0)).copy(role = role)

    /** The two ends of a stretch are not its road: without one there is a marker and nothing else. */
    @Test
    fun aStretchIsDrawnAlongItsRoadOrNotAtAll() {
        val road = listOf(Coordinate(41.0, -1.0), Coordinate(41.0, -1.02), Coordinate(41.05, -1.02), Coordinate(41.05, -1.0))
        val store = RadarStore(listOf(stretch("known", Role.AVERAGE_SPEED_SECTION), stretch("unknown", Role.MOBILE_CORRIDOR)))
        val (known, unknown) = visibleItems(store, box, now) { id -> road.takeIf { id == "known" } }
        assertEquals(listOf(road), known.lines)
        assertTrue(unknown.lines.isEmpty())
        assertEquals(null, lineStyle(unknown))
        assertEquals(unknown.radar.start, unknown.at)
    }

    @Test
    fun theIdleCardRanksTheActualStretchRoadAheadOfANearbyPoint() {
        val id = "dgt_invive-curve-road"
        val line = Fixtures.roads.line(id)!!
        val bend = line.coordinate(line.length / 2)
        val stretch = Fixtures.vectorStore.radar(id)!!
        val point = radar("point", bend.latitude + 0.001, bend.longitude)
        val store = RadarStore(listOf(point, stretch))
        assertTrue(RadarStore.distance(bend, stretch) > 200.0)
        val card = mapCard(LocationAccess.READY, null, bend, store, now, es, roads = Fixtures.roads) as MapCard.Nearest
        assertEquals(0, card.content.distanceMetres)
    }

    @Test
    fun theIdleCardRejectsABendOutsideTheRadiusEvenWhenItsChordCrossesMe() {
        val roads = RoadGeometry.decode("""{"version":1,"features":{"bend":{"line":"_yfyF~|qE_sN_sN~rN_sN"}}}""".toByteArray())
        val stretch = radar("bend", 41.0, -1.08, Kind.STRETCH, Coordinate(41.0, -0.92))
        val store = RadarStore(listOf(stretch))
        assertEquals(stretch, store.candidates(me, Thresholds.mapRadiusM, now).single())
        assertTrue(stretch.id in roads.lineCandidates(me, Thresholds.mapRadiusM))
        assertTrue(RadarStore.distance(me, stretch, roads) > Thresholds.mapRadiusM)
        assertEquals(MapCard.NoneNearby(false), mapCard(LocationAccess.READY, null, me, store, now, es, roads = roads))
    }

    @Test
    fun aCorridorsMarkerIsHalfwayAlongItsRoadAndASectionsIsAtItsStart() {
        // 1 km east, then 3 km north: halfway is 1 km up the second leg.
        val corner = Geo.destination(me, 90.0, 1000.0)
        val road = listOf(me, corner, Geo.destination(corner, 0.0, 3000.0))
        val corridor = MapItem(stretch("c", Role.MOBILE_CORRIDOR), listOf(road))
        val expected = Geo.destination(corner, 0.0, 1000.0)
        assertTrue(Geo.distance(expected, corridor.at) <= 2.0)
        assertEquals(me, MapItem(stretch("s", Role.AVERAGE_SPEED_SECTION), listOf(road)).at)
    }

    @Test
    fun theSectionStandsOutAndTheHintsAreThinAndDashed() {
        val road = listOf(me, Coordinate(41.05, -1.0))
        val section = lineStyle(MapItem(stretch("s", Role.AVERAGE_SPEED_SECTION), listOf(road)))!!
        val corridor = lineStyle(MapItem(stretch("c", Role.MOBILE_CORRIDOR), listOf(road)))!!
        val street = lineStyle(MapItem(streetPoint("a", 0.0), listOf(road)))!!
        assertEquals(LineStyle(0xFFFF9F0A.toInt(), 217, 3.5f, null, ends = true), section)
        assertEquals(LineStyle(0xFFFF9F0A.toInt(), 115, 2.5f, listOf(10f, 6f)), corridor)
        assertEquals(0xFF0A84FF.toInt(), street.color)
        assertEquals(115, street.alpha)
        assertEquals(2.5f, street.widthDp)
        assertTrue(street.dashDp!!.first() < corridor.dashDp!!.first(), "short dashes")
        assertEquals(null, lineStyle(MapItem(radar("p", 41.0))))
    }

    private fun streetPoint(id: String, metres: Double, name: String = "Calle Mayor", source: String = "leon", from: String = "2026-12-23T23:00:00Z") =
        radar(id, 41.0, kind = Kind.MOBILE_ANNOUNCED).copy(
            start = Geo.destination(me, 90.0, metres), name = name, source = source,
            validFrom = Instant.parse(from), validTo = Instant.parse("2026-12-25T23:00:00Z"),
        )

    /** One marker in the middle and a line from end to end, whatever the order of the feed; the store keeps every point. */
    @Test
    fun anAnnouncedStreetIsOneMarkerWithALine() {
        val points = listOf(streetPoint("c", 800.0), streetPoint("a", 0.0), streetPoint("d", 1200.0), streetPoint("b", 500.0))
        val store = RadarStore(points)
        val item = visibleItems(store, box, now).single()
        assertTrue(item.radar.id in listOf("b", "c"), "the middle, not an end: ${item.radar.id}")
        assertTrue(item.isStreet)
        val ends = listOf("a", "b", "c", "d").map { id -> points.first { it.id == id }.start }
        assertTrue(item.lines.single() == ends || item.lines.single() == ends.reversed(), "from one end to the other")
        assertEquals(4, store.candidates(me, Thresholds.mapRadiusM, now).size, "the alerts keep every point")
    }

    @Test
    fun theStreetIdGroupsDistantCirclesAndTheMarkerFollowsTheLongestPart() {
        val corner = Geo.destination(me, 90.0, 1000.0)
        val long = Polyline(listOf(me, corner, Geo.destination(corner, 0.0, 3000.0)))
        val short = Polyline(listOf(Coordinate(41.0, -0.7), Coordinate(41.001, -0.7)))
        val a = streetPoint("a", 8000.0).copy(street = "one", streetLines = listOf(short, long))
        val b = a.copy(id = "b", name = "Another label", start = short.vertices.first())
        val store = RadarStore(listOf(a, b))
        val item = visibleItems(store, box, now).single()
        assertEquals(listOf(short.vertices, long.vertices), item.lines)
        assertTrue(Geo.distance(Geo.destination(corner, 0.0, 1000.0), item.at) < 2.0)
        assertEquals(item, visibleItems(store, MapBox(40.99, 41.01, -0.71, -0.69), now).single())
        assertTrue(visibleItems(store, MapBox(40.99, 41.01, -0.86, -0.84), now).isEmpty())
        assertEquals(0, (card(store = store) as MapCard.Nearest).content.distanceMetres)
        val separate = a.copy(id = "other", street = "two")
        assertEquals(2, visibleItems(RadarStore(listOf(a, separate)), box, now).size)
    }

    @Test
    fun pointsOfTheSameNameFarApartAreTwoStreets() {
        val far = Thresholds.announcedStreetLinkM + 100
        val points = listOf(
            streetPoint("a1", 0.0), streetPoint("a2", 300.0),
            streetPoint("b1", 300 + far), streetPoint("b2", 600 + far), streetPoint("alone", 600 + far * 2),
        )
        val items = visibleItems(RadarStore(points), box, now)
        assertEquals(3, items.size)
        assertEquals(2, items.count { it.isStreet })
        assertTrue(items.single { it.radar.id == "alone" }.lines.isEmpty())
    }

    @Test
    fun onlyTheSameAnnouncementIsMerged() {
        val points = listOf(
            streetPoint("base", 0.0), streetPoint("name", 100.0, name = "Calle Menor"), streetPoint("source", 200.0, source = "murcia"),
            streetPoint("date", 300.0, from = "2026-12-22T23:00:00Z"), radar("fixed", 41.0).copy(name = "Calle Mayor", source = "leon"),
        )
        assertEquals(listOf("base", "name", "source", "date", "fixed"), visibleItems(RadarStore(points), box, now).map { it.radar.id })
    }

    /** Panning past a part of a street keeps its marker where it was: the whole street is one item or none. */
    @Test
    fun aStreetAtTheEdgeOfTheMapKeepsItsMarker() {
        val store = RadarStore(listOf(streetPoint("in", 0.0), streetPoint("mid", 800.0), streetPoint("out", 1500.0)))
        assertEquals(listOf("mid"), visibleItems(store, MapBox(40.9, 41.1, -1.1, -0.998), now).map { it.radar.id })
        assertEquals(emptyList<String>(), visibleItems(store, MapBox(40.9, 41.1, -1.1, -1.01), now).map { it.radar.id })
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
        val drawn = madridDays(clock).map { currentTime / 60_000 to visibleItems(store, box, clock()).map { it.radar.id } }.take(3).toList()
        assertEquals(listOf(0L to emptyList(), 30L to listOf("tomorrow"), (30L + 24 * 60) to emptyList<String>()), drawn)
    }

    @Test
    fun zoomedOutTheMarkersAreCappedAndStillCoverTheMap() {
        val spain = MapBox(south = 36.0, north = 44.0, west = -9.0, east = 3.0)
        val store = RadarStore((0 until 80 * 80).map { radar("r$it", 36.0 + (it / 80) * 0.1, -9.0 + (it % 80) * 0.15) })
        val drawn = visibleItems(store, spain, now)
        assertTrue(drawn.size in 50..MAX_MARKERS, "${drawn.size}")
        for (south in listOf(true, false)) for (west in listOf(true, false)) {
            assertTrue(drawn.any { (it.radar.start.latitude < 40) == south && (it.radar.start.longitude < -3) == west })
        }
        // A small pan keeps the same markers, apart from the edges.
        val panned = visibleItems(store, MapBox(36.05, 44.05, -8.95, 3.05), now)
        assertTrue(panned.count { it in drawn } > drawn.size * 3 / 4, "${panned.count { it in drawn }} of ${drawn.size}")
    }
}
