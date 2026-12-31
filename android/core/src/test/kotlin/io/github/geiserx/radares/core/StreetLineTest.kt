// SPDX-License-Identifier: GPL-3.0-or-later

package io.github.geiserx.radares.core

import io.github.geiserx.radares.core.engine.AlertEngine
import io.github.geiserx.radares.core.engine.AlertEvent
import io.github.geiserx.radares.core.engine.DrivePhase
import io.github.geiserx.radares.core.engine.Level
import io.github.geiserx.radares.core.engine.PassLedger
import io.github.geiserx.radares.core.engine.RoadApproach
import io.github.geiserx.radares.core.engine.RoadHistory
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.roads.Polyline
import kotlinx.serialization.json.Json
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

class StreetLineTest {
    // North for 2.2 km then east for 3.4 km. The second carriageway lies 170 m to the west.
    private val parts = """["_ocsF~|hQ_|B??_yF", "bad!", "??", "????", 7, null, "_ocsFniiQ_|B?"]"""
    private val north = at(40.01, -3.0)
    private val west = at(40.01, -3.002)
    private val east = at(40.02, -2.97)

    private fun feed(lines: String? = parts): RadarStore {
        fun point(id: String, lat: Double, carriesLines: Boolean): String {
            val street = if (lines == null) "" else ""","street":"mayor""""
            val geometry = if (carriesLines && lines != null) ""","lines":$lines""" else ""
            return """{"id":"$id","geometry":{"type":"Point","coordinates":[-3,$lat]},
                "properties":{"kind":"mobile_announced","source":"test","name":"Calle Mayor",
                "valid_from":"2026-10-07","valid_to":"2026-10-07"$street$geometry}}"""
        }
        return RadarStore.load("""{"type":"FeatureCollection","features":[
            ${point("a", 40.0, true)},${point("b", 40.001, false)}]}""".toByteArray())
    }

    private fun engine(store: RadarStore = feed()) = AlertEngine(store, PassLedger(), locale = Fixtures.es)

    @Test
    fun validPartsAreSharedAndDiscoverableFarFromEveryCircle() {
        val store = feed()
        val (a, b) = store.all
        assertEquals("mayor", a.street)
        assertSame(a.streetLines, b.streetLines)
        assertEquals(2, a.streetLines.size)
        assertFalse(a.isLine)
        assertEquals(0.0, RadarStore.distance(east, a), 0.01)
        assertEquals(0.0, RadarStore.distance(west, b), 0.01)
        assertTrue(store.candidates(east, 50.0, t0).isNotEmpty())
        assertTrue(store.candidates(at(40.01, -3.001), 40.0, t0).isEmpty())
    }

    @Test
    fun aSerializedRadarKeepsItsStreetPartsAndRebuildsTheirDistances() {
        val radar = feed().all.first()
        val decoded = Json.decodeFromString(Radar.serializer(), Json.encodeToString(Radar.serializer(), radar))
        assertEquals(radar, decoded)
        assertEquals(0.0, RadarStore.distance(east, decoded), 0.01)
        assertTrue(Json.decodeFromString(Radar.serializer(), Json.encodeToString(Radar.serializer(), makeRadar())).streetLines.isEmpty())
    }

    @Test
    fun aDriveAroundACurveWarnsJustOnceInEitherDirection() {
        val vertices = mutableListOf(north)
        for (heading in listOf(0.0, 15.0, 30.0, 45.0, 60.0, 75.0, 90.0)) {
            vertices.add(Geo.destination(vertices.last(), heading, 80.0))
        }
        val curve = Polyline(vertices)
        val circles = feed().all.mapIndexed { i, radar -> radar.copy(start = vertices[i * 5], streetLines = listOf(curve)) }
        for (points in listOf(vertices, vertices.reversed())) {
            val engine = engine(RadarStore(circles))
            val events = points.zipWithNext().flatMapIndexed { i, (from, to) ->
                engine.ingest(makeFix(from, t0.plusSeconds(4L * i), speed = 20.0, course = Geo.bearing(from, to)))
            }
            assertEquals(AlertEvent.Kind.Warn(Level.FULL), events.single().kind)
        }
    }

    @Test
    fun oneWarningSurvivesBendsBranchChangesFeedReplacementAndRelaunch() {
        val store = feed()
        val engine = engine(store)
        val first = engine.ingest(makeFix(north, t0)).single()
        assertEquals(AlertEvent.Kind.Warn(Level.FULL), first.kind)
        assertTrue(first.phrase!!.spoken.contains("Calle Mayor"))
        assertNull(engine.snapshot.stretch)
        assertTrue(engine.ingest(makeFix(east, t0.plusSeconds(120), course = 90.0)).isEmpty())
        val replacement = RadarStore(listOf(store.all.last()))
        assertTrue(engine.replace(replacement).isEmpty())
        val resumed = AlertEngine(replacement, engine.ledger)
        assertTrue(resumed.ingest(makeFix(west, t0.plusSeconds(240), course = 180.0)).isEmpty())
        assertEquals(1, resumed.ledger.entries.size)
        assertEquals(0.0, resumed.ledger.entries.single().farthestMetres, 0.01)
    }

    private fun assertSilentCleanup(event: AlertEvent, id: String) {
        assertEquals(AlertEvent.Kind.Passed, event.kind)
        assertEquals(id, event.radar?.passId)
        assertEquals(listOf(id), event.notificationIds)
        assertNull(event.phrase)
        assertEquals(DrivePhase.WATCHING, event.content.phase)
    }

    @Test
    fun addingStreetGeometryBeforeArrivalClosesThePassAndKeepsTheCooldown() {
        val point = feed(null).all.first()
        val engine = engine(RadarStore(listOf(point)))
        val fixes = straightFixes(point.start, 0.0, 20.0, 320.0, 100.0)
        val warning = fixes.take(3).flatMap(engine::ingest).single()
        assertEquals(AlertEvent.Kind.Warn(Level.FULL), warning.kind)
        assertEquals(260.0, warning.distance!!, 0.01)
        val original = engine.ledger.entries.single()
        val street = feed()
        assertSilentCleanup(engine.replace(street).single(), point.id)
        val migrated = engine.ledger.entries.single()
        assertEquals("street:mayor", migrated.id)
        assertEquals(original.firedAt, migrated.firedAt)
        assertEquals(fixes[2].timestamp, migrated.passedAt)
        assertTrue(fixes.drop(3).flatMap(engine::ingest).isEmpty())

        // The process can also die before the refreshed ledger reaches disk.
        val resumed = AlertEngine(street, PassLedger(listOf(original)))
        assertSilentCleanup(resumed.ingest(fixes[3]).single(), point.id)
        assertEquals(fixes[3].timestamp, resumed.ledger.entries.single().passedAt)
        assertTrue(fixes.drop(4).flatMap(resumed::ingest).isEmpty())

        val closed = original.copy(passedAt = t0.plusSeconds(15))
        val cooling = AlertEngine(RadarStore(listOf(point)), PassLedger(listOf(closed)))
        assertTrue(cooling.replace(street).isEmpty())
        assertTrue(cooling.ingest(makeFix(north, t0.plusSeconds(80))).isEmpty())
        assertEquals(closed.passedAt, cooling.ledger.entry("street:mayor")?.passedAt)
    }

    @Test
    fun mergingOnTheStreetCleansBothTagsAndKeepsTheSpokenPassOpen() {
        val ledger = PassLedger(listOf(
            PassLedger.Entry("a", t0),
            PassLedger.Entry("b", t0.plusSeconds(1), Level.VISUAL, paced = true),
        ))
        val engine = AlertEngine(feed(), ledger)
        val cleanup = engine.ingest(makeFix(north, t0.plusSeconds(60)))
        assertEquals(2, cleanup.size)
        assertSilentCleanup(cleanup[0], "a")
        assertSilentCleanup(cleanup[1], "b")
        val migrated = engine.ledger.entries.single()
        assertEquals(Level.FULL, migrated.level)
        assertNull(migrated.passedAt)
        val exit = (61L..63L).flatMap { engine.ingest(makeFix(at(40.01, -3.001), t0.plusSeconds(it))) }.single()
        assertEquals(DrivePhase.PASSED, exit.content.phase)
        assertFalse(exit.notificationIds.any { it == "a" || it == "b" })
    }

    private fun assertStreetStillWarns(entry: PassLedger.Entry) {
        val engine = AlertEngine(feed(null), PassLedger(listOf(entry)))
        val cleanup = engine.replace(feed())
        if (entry.hidden) assertTrue(cleanup.isEmpty()) else assertSilentCleanup(cleanup.single(), entry.id)
        assertTrue(engine.ledger.entries.isEmpty())
        val warning = engine.ingest(makeFix(north, t0.plusSeconds(10))).single()
        assertEquals(AlertEvent.Kind.Warn(Level.FULL), warning.kind)
        assertNotNull(warning.phrase)
        assertEquals(listOf("street:mayor"), warning.notificationIds)
    }

    @Test
    fun heldPointDoesNotConsumeTheStreetWarning() =
        assertStreetStillWarns(PassLedger.Entry("a", t0, Level.VISUAL, held = true))

    @Test
    fun hiddenPointDoesNotConsumeTheStreetWarning() =
        assertStreetStillWarns(PassLedger.Entry("a", t0, Level.VISUAL, hidden = true, opposite = true))

    @Test
    fun oppositePointDoesNotConsumeTheStreetWarning() =
        assertStreetStillWarns(PassLedger.Entry("a", t0, Level.VISUAL, opposite = true))

    @Test
    fun pacedPointDoesNotConsumeTheStreetWarning() =
        assertStreetStillWarns(PassLedger.Entry("a", t0, Level.VISUAL, paced = true))

    @Test
    fun removingStreetGeometryClosesTheNotificationAndCoolsEveryRetainedCircle() {
        val engine = engine()
        val warning = engine.ingest(makeFix(north, t0)).single()
        assertNotNull(warning.phrase)
        val circles = feed("[]")
        assertSilentCleanup(engine.replace(circles).single(), "street:mayor")
        assertEquals(setOf("a", "b"), engine.ledger.entries.map { it.id }.toSet())
        for (entry in engine.ledger.entries) {
            assertEquals(t0, entry.firedAt)
            assertEquals(t0, entry.passedAt)
        }
        val approach = straightFixes(circles.all.first().start, 0.0, 20.0, 320.0, 200.0, start = t0.plusSeconds(60))
        assertTrue(approach.flatMap(engine::ingest).isEmpty())
        assertTrue(engine.replace(feed()).isEmpty())
        assertTrue(engine.ingest(makeFix(north, t0.plusSeconds(100))).isEmpty())
    }

    @Test
    fun eachCarriagewayWorksInBothDirections() {
        for (point in listOf(north, west)) for (heading in listOf(0.0, 180.0)) {
            assertEquals(AlertEvent.Kind.Warn(Level.FULL), engine().ingest(makeFix(point, t0, course = heading)).single().kind)
        }
    }

    @Test
    fun aParallelRoadAndAPerpendicularCrossingStaySilent() {
        val parallel = engine()
        val crossing = engine()
        for (i in -10..10) {
            val time = t0.plusSeconds(i.toLong())
            assertTrue(parallel.ingest(makeFix(at(40.01 + i * 0.0001, -3.001), time)).isEmpty())
            assertTrue(crossing.ingest(makeFix(at(40.01, -3.0 + i * 0.0001), time, course = 90.0)).isEmpty())
        }
        assertTrue(engine().ingest(makeFix(north, t0, speed = 0.0, course = null)).isEmpty())
    }

    @Test
    fun theHeadingAndAccuracyCutoffsAreInclusive() {
        val offset = Geo.destination(north, 90.0, 29.0)
        assertTrue(engine().ingest(makeFix(offset, t0)).isEmpty())
        assertEquals(1, engine().ingest(makeFix(offset, t0, accuracy = 20.0, course = 45.0)).size)
        assertTrue(engine().ingest(makeFix(offset, t0, accuracy = 20.0, course = 45.1)).isEmpty())
    }

    @Test
    fun aPassEndsAfterThreeConsecutiveMissesAndBothCooldownConditionsApply() {
        val engine = engine()
        val outside = at(40.01, -3.001)
        fun drive(second: Long, point: Coordinate) =
            engine.ingest(makeFix(point, t0.plusSeconds(second)))
        assertEquals(1, drive(0, north).size)
        assertTrue(drive(1, outside).isEmpty())
        assertTrue(drive(2, west).isEmpty())
        assertTrue(drive(3, outside).isEmpty())
        assertTrue(drive(4, outside).isEmpty())
        assertEquals(AlertEvent.Kind.Passed, drive(5, outside).single().kind)
        assertTrue(drive(605, north).isEmpty())
        assertTrue(drive(606, at(40.01, -3.04)).isEmpty())
        assertEquals(AlertEvent.Kind.Warn(Level.FULL), drive(607, north).single().kind)
    }

    @Test
    fun overlappingStreetsRespectPacingAndUpgradeOnlyOnce() {
        val a = feed().all.first()
        val b = a.copy(id = "other", street = "other", name = "Calle Nueva")
        val engine = engine(RadarStore(listOf(a, b)))
        val events = (0L..15L).flatMap { second ->
            engine.ingest(makeFix(north, t0.plusSeconds(second))).map { second to it }
        }
        assertEquals(listOf(0L, 8L), events.filter { it.second.phrase != null }.map { it.first })
        assertEquals(listOf(Level.FULL, Level.VISUAL, Level.FULL), events.map { (it.second.kind as AlertEvent.Kind.Warn).level })
        assertEquals(2, engine.ledger.entries.size)
    }

    @Test
    fun expiryUsesMidnightInMadridEvenDuringAnOpenPass() {
        val midnight = madridDate(2026, 10, 8, 0)
        assertTrue(engine().ingest(makeFix(north, midnight)).isEmpty())
        val engine = engine()
        assertEquals(1, engine.ingest(makeFix(north, midnight.minusSeconds(1))).size)
        val cleanup = engine.ingest(makeFix(north, midnight)).single()
        assertEquals(AlertEvent.Kind.Passed, cleanup.kind)
        assertNull(cleanup.phrase)
        assertEquals(DrivePhase.WATCHING, cleanup.content.phase)
        assertEquals(midnight, engine.ledger.entries.single().passedAt)
        assertNull(engine.snapshot.next)
        assertTrue(engine.ingest(makeFix(north, midnight.plusSeconds(1))).isEmpty())
    }

    @Test
    fun theNextDaysSiblingKeepsTheSamePassOpenAcrossMadridMidnight() {
        val midnight = madridDate(2026, 10, 8, 0)
        val (today, other) = feed().all
        val tomorrow = other.copy(validFrom = midnight, validTo = midnight)
        val store = RadarStore(listOf(today, tomorrow))
        val engine = engine(store)
        assertEquals(today, engine.ingest(makeFix(north, midnight.minusSeconds(1))).single().radar)
        assertEquals(tomorrow, store.candidates(north, 50.0, midnight).single())
        assertTrue(engine.ingest(makeFix(north, midnight)).isEmpty())
        assertEquals(tomorrow, engine.snapshot.next)
        assertNull(engine.ledger.entries.single().passedAt)
    }

    @Test
    fun emptyMalformedAndLegacyGeometryKeepThePointRule() {
        for (lines in listOf(null, "[]", """["?", "????", "bad!"]""")) {
            val store = feed(lines)
            assertTrue(store.all.all { it.streetLines.isEmpty() })
            if (lines == null) assertTrue(store.all.all { it.street == null })
            val engine = engine(store)
            assertTrue(engine.ingest(makeFix(east, t0, course = 90.0)).isEmpty())
            val fixes = straightFixes(store.all.first().start, 0.0, 15.0, 600.0, 300.0, start = t0.plusSeconds(1))
            assertTrue(fixes.flatMap(engine::ingest).any { it.kind == AlertEvent.Kind.Warn(Level.FULL) })
        }
    }

    @Test
    fun matchingFiltersWrongWayAndImplausibleLegsBeforeChoosingTheNearest() {
        val hairpin = Polyline(listOf(at(40.0, -3.0), at(40.02, -3.0), at(40.02, -3.0002), at(40.0, -3.0002)))
        val lines = listOf(hairpin)
        val atReturn = at(40.01, -3.0002)
        assertEquals(0, RoadApproach.match(lines, atReturn, 0.0, 5.0)!!.projection.segmentIndex)
        val previous = RoadHistory(0, hairpin.project(north).alongMetres, t0)
        assertNull(RoadApproach.match(lines, atReturn, 180.0, 5.0, previous = previous, now = t0.plusSeconds(1), speedMps = 20.0))
        assertNotNull(RoadApproach.match(lines, atReturn, 180.0, 5.0))
    }

    @Test
    fun aSectionPointOnAnAnnouncedStreetRemainsIndependent() {
        val a = feed().all.first()
        val json = """{"type":"FeatureCollection","features":[
            {"id":"a","geometry":{"type":"LineString","coordinates":[[-3,40],[-3,40.02]]},
             "properties":{"kind":"mobile_announced","street":"mayor","lines":$parts}},
            {"id":"s","geometry":{"type":"Point","coordinates":[-3,40]},"properties":{"kind":"section"}}]}"""
        val store = RadarStore.load(json.toByteArray())
        assertEquals(a.start, store.radar("s")!!.start)
        assertEquals(Kind.SECTION, store.radar("s")!!.kind)
        assertFalse(store.radar("a")!!.isLine)
    }
}
