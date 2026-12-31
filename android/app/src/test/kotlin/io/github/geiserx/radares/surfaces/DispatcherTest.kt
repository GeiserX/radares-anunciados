// SPDX-License-Identifier: GPL-3.0-or-later
//
// Every route vector driven through the app's own drive path: DriveController -> AlertEngine -> AlertDispatcher,
// with a fake voice and a fake notification poster. What the voice says must be, in order, exactly the vector's
// `spoken` lines; every warning and stretch entry posts one notification, silent for the opposite flow.

package io.github.geiserx.radares.surfaces

import io.github.geiserx.radares.FakePoster
import io.github.geiserx.radares.FakeSpeaker
import io.github.geiserx.radares.Fixtures
import io.github.geiserx.radares.RecordingEvents
import io.github.geiserx.radares.core.engine.AlertEngine
import io.github.geiserx.radares.core.engine.AlertEvent
import io.github.geiserx.radares.core.engine.DriveContent
import io.github.geiserx.radares.core.engine.PassLedger
import io.github.geiserx.radares.core.engine.PassLedgerFile
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import io.github.geiserx.radares.core.roads.Polyline
import io.github.geiserx.radares.drive.DriveController
import io.github.geiserx.radares.drive.Wake
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.TestFactory
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.time.Instant
import java.util.Locale

class DispatcherTest {

    private class Run(val speaker: FakeSpeaker, val poster: FakePoster, val events: RecordingEvents)

    private fun drive(vector: Fixtures.Vector, refreshRoads: Boolean = false): Run {
        val speaker = FakeSpeaker()
        val poster = FakePoster()
        val events = RecordingEvents()
        var seq = 0
        val dispatcher = AlertDispatcher(speaker, poster, events, { ++seq }, vector.locale)
        var now = vector.fixes.first().timestamp
        var saved = PassLedger()
        val controller = DriveController(
            clock = { now },
            // The wall-clock default, exactly as the core vector suite builds the engine; the ledger carries over
            // from one drive to the next as passes.json does in the app.
            engineFactory = { resuming ->
                AlertEngine(Fixtures.vectorStore, if (resuming) saved else saved.copy(stretch = null),
                    if (vector.roadsDisabled || refreshRoads) null else Fixtures.roads, locale = vector.locale)
            },
            sink = dispatcher,
            events = events,
            ledgerSaver = { saved = it },
            armFence = {},
            stopService = {},
            recentInVehicle = { true },
            locale = vector.locale,
        )
        controller.onWake(Wake.InVehicle)
        for ((index, fix) in vector.fixes.withIndex()) {
            if (refreshRoads && index == 1) controller.replaceStore(Fixtures.vectorStore, Fixtures.roads)
            now = fix.timestamp
            controller.onFix(fix)
        }
        return Run(speaker, poster, events)
    }

    @TestFactory
    fun everyVectorSpeaksItsSentences(): List<DynamicTest> = Fixtures.vectors().filterNot { it.negativeControl }.map { vector ->
        DynamicTest.dynamicTest(vector.name) {
            val run = drive(vector)
            assertEquals(vector.expected.mapNotNull { it.spoken }, run.speaker.spoken, "spoken sentences of ${vector.name}")
            val warnings = vector.expected.filter { it.kind == "warn" || it.kind == "stretchEntered" }
            assertEquals(warnings.size, run.poster.posted.size, "notifications of ${vector.name}")
            warnings.zip(run.poster.posted).forEach { (expected, posted) ->
                expected.radar?.let { assertTrue(posted.tag.startsWith("$it#"), "tag ${posted.tag} for $it") }
                if (expected.opposite == true) {
                    assertTrue(posted.silent, "opposite flow is silent in ${vector.name}")
                    assertTrue(posted.text.title.endsWith(", sentido contrario"), posted.text.title)
                }
            }
            val passed = vector.expected.filter { it.kind == "passed" }.mapNotNull { it.radar }
            assertEquals(passed, run.poster.removed, "removed on pass in ${vector.name}")
        }
    }

    @Test
    fun theSameFeedGetsRoadMatchingAsSoonAsItsSidecarArrives() {
        val vector = Fixtures.vectors().single { it.name == "road-hairpin" }
        val run = drive(vector, refreshRoads = true)
        assertEquals(vector.expected.mapNotNull { it.spoken }, run.speaker.spoken)
        assertEquals(1, run.poster.posted.size)
    }

    @Test
    fun theNegativeControlDiffers() {
        val control = Fixtures.vectors().single { it.negativeControl && !it.roadFixture }
        val run = drive(control)
        // The vector is deliberately wrong (it expects no warning); the app path must warn, so the two differ.
        assertNotEquals(control.expected.count { it.kind == "warn" }, run.poster.posted.size)
    }

    @Test
    fun passSequenceMakesEveryTagUnique() {
        val run = drive(Fixtures.vectors().single { it.name == "a2-uturn-11min-3km" })
        assertEquals(2, run.poster.posted.size)
        assertEquals(2, run.poster.posted.map { it.tag }.toSet().size)
    }

    @Test
    fun aVoiceFailureIsLoggedAndTheNotificationStillPosts() {
        val vector = Fixtures.vectors().single { it.name == "a2-120kmh-ne" }
        val speaker = FakeSpeaker(failWith = "voice missing for es-ES")
        val poster = FakePoster()
        val events = RecordingEvents()
        val dispatcher = AlertDispatcher(speaker, poster, events, { 1 }, vector.locale)
        val engine = AlertEngine(Fixtures.store, PassLedger(), locale = vector.locale)
        vector.fixes.forEach { fix -> engine.ingest(fix).forEach { dispatcher.handle(it, fix) } }
        assertEquals(1, poster.posted.size)
        val (_, sinks, spoken) = events.alerts.single()
        assertEquals(listOf("notification" to true, "speech" to false), sinks.map { it.sink to it.ok })
        assertEquals(null, spoken, "the row never claims a sentence the voice did not say")
    }

    @Test
    fun theEndOfTheDriveRemovesTheWarnings() {
        val poster = FakePoster()
        val content = DriveContent.watching(Instant.EPOCH, Locale.forLanguageTag("es-ES"))
        AlertDispatcher(FakeSpeaker(), poster, RecordingEvents(), { 1 }, Locale.forLanguageTag("es-ES"))
            .handle(AlertEvent(AlertEvent.Kind.DriveEnded, content = content), null)
        assertEquals(1, poster.clears)
    }

    @Test
    fun theOriginalNotificationIsRemovedAfterThePointBecomesAStreet(@TempDir dir: File) {
        val now = Instant.parse("2026-10-07T10:00:00Z")
        val start = Coordinate(41.0, -1.0)
        val point = Radar("point", Kind.MOBILE_ANNOUNCED, Role.POINT, start, name = "Mayor",
            validFrom = now.minusSeconds(86400), source = "test", attribution = "test")
        val street = point.copy(street = "mayor", streetLines = listOf(Polyline(listOf(start, Geo.destination(start, 0.0, 1000.0)))))
        val poster = FakePoster()
        val dispatcher = AlertDispatcher(FakeSpeaker(), poster, RecordingEvents(), { 1 })
        val file = PassLedgerFile(File(dir, "passes.json"))
        fun controller(radar: Radar) = DriveController(
            clock = { now },
            engineFactory = { AlertEngine(RadarStore(listOf(radar)), file.load()) },
            sink = dispatcher, events = RecordingEvents(), ledgerSaver = { assertTrue(file.save(it)) },
            armFence = {}, stopService = {}, recentInVehicle = { true },
        ).also { it.onWake(Wake.InVehicle) }
        fun fix(second: Long, heading: Double, metres: Double) =
            Fix(Geo.destination(start, heading, metres), now.plusSeconds(second), 20.0, 0.0, 5.0)
        val drive = controller(point)
        for (i in 0L..2L) drive.onFix(fix(i, 180.0, 300.0 - 20 * i))
        assertEquals("point#1", poster.posted.single().tag)
        drive.replaceStore(RadarStore(listOf(street)))
        assertEquals(listOf("point"), poster.removed)
        assertEquals("street:mayor", file.load().entries.single().id)
        assertEquals(now.plusSeconds(2), file.load().entries.single().passedAt)
        val resumed = controller(street.copy(id = "sibling"))
        resumed.onFix(fix(20, 0.0, 100.0))
        for (i in 21L..23L) resumed.onFix(fix(i, 90.0, 100.0))
        assertEquals(1, poster.posted.size)
        assertEquals(listOf("point"), poster.removed)
    }

    /** The feed drops a radar already warned about: its notification goes at once and nothing is said. */
    @Test
    fun aWarnedRadarTheNewFeedDroppedLosesItsNotification() {
        val vector = Fixtures.vectors().single { it.name == "a2-120kmh-ne" }
        val speaker = FakeSpeaker()
        val poster = FakePoster()
        var now = vector.fixes.first().timestamp
        var saved = PassLedger()
        val controller = DriveController(
            clock = { now },
            engineFactory = { AlertEngine(Fixtures.store, PassLedger(), locale = vector.locale) },
            sink = AlertDispatcher(speaker, poster, RecordingEvents(), { 1 }, vector.locale),
            events = RecordingEvents(),
            ledgerSaver = { saved = it },
            armFence = {},
            stopService = {},
            recentInVehicle = { true },
            locale = vector.locale,
        )
        controller.onWake(Wake.InVehicle)
        for (fix in vector.fixes) {
            now = fix.timestamp
            controller.onFix(fix)
            if (poster.posted.isNotEmpty()) break
        }
        val warned = poster.posted.single().tag.substringBefore('#')
        val said = speaker.spoken.toList()
        controller.replaceStore(RadarStore(Fixtures.store.all))
        assertEquals(emptyList<String>(), poster.removed, "still in the feed")
        controller.replaceStore(RadarStore(emptyList()))
        assertEquals(listOf(warned), poster.removed)
        assertEquals(said, speaker.spoken)
        assertTrue(saved.entry(warned)?.passedAt != null, "a relaunch does not open it again")
    }
}
