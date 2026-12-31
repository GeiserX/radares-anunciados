// SPDX-License-Identifier: GPL-3.0-or-later
// Port of AlertEngineTripTests.swift: whole drives over synthetic radars for the rules a single-pass vector cannot show:
// the return trip past a radar first met from the other side, the voice after the pacing gap, positions without a speed,
// sparse fixes, and a feed swapped in the middle of a drive.

package io.github.geiserx.radares.core

import io.github.geiserx.radares.core.engine.AlertEngine
import io.github.geiserx.radares.core.engine.AlertEvent
import io.github.geiserx.radares.core.engine.DrivePhase
import io.github.geiserx.radares.core.engine.DriveSignal
import io.github.geiserx.radares.core.engine.DrivingDetector
import io.github.geiserx.radares.core.engine.Level
import io.github.geiserx.radares.core.engine.PassLedger
import io.github.geiserx.radares.core.engine.PassTracker
import io.github.geiserx.radares.core.engine.SpeedEstimator
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.geo.Geo
import io.github.geiserx.radares.core.health.StretchExitReason
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

class EngineTripTest {
    private val gate = at(41.3, -1.9)

    private fun engine(vararg radars: Radar, ledger: PassLedger = PassLedger()) = AlertEngine(RadarStore(radars.toList()), ledger, locale = Fixtures.es)
    private fun levels(events: List<AlertEvent>) = events.mapNotNull { (it.kind as? AlertEvent.Kind.Warn)?.level }
    private fun drive(engine: AlertEngine, fixes: List<Fix>) = fixes.flatMap { engine.ingest(it) }

    /// Out against the monitored flow, back with it three minutes later: far inside the ten-minute cooldown, and the way
    /// back is the one that can cost a fine.
    @Test
    fun theReturnTripWarnsInFullAfterAnOppositePass() {
        val engine = engine(makeRadar(id = "r", start = gate, bearing = 90.0))
        assertEquals(listOf(Level.VISUAL), levels(drive(engine, straightFixes(gate, 270.0, 25.0, 1000.0, 600.0))))
        val back = drive(engine, straightFixes(gate, 90.0, 25.0, 1000.0, 600.0, start = t0.plusSeconds(180.0)))
        assertEquals(listOf(Level.FULL), levels(back))
        assertNotNull(back.first().phrase)
        val again = drive(engine, straightFixes(gate, 90.0, 25.0, 1000.0, 600.0, start = t0.plusSeconds(400.0)))
        assertEquals(emptyList<Level>(), levels(again), "the full warning spends the pass as before")
    }

    @Test
    fun anOppositeReturnAfterAFullPassStaysQuiet() {
        val engine = engine(makeRadar(id = "r", start = gate, bearing = 90.0))
        assertEquals(listOf(Level.FULL), levels(drive(engine, straightFixes(gate, 90.0, 25.0, 1000.0, 600.0))))
        assertEquals(emptyList<Level>(), levels(drive(engine, straightFixes(gate, 270.0, 25.0, 1000.0, 600.0, start = t0.plusSeconds(180.0)))))
    }

    @Test
    fun aSectionShownOppositeIsEnteredOnTheReturn() {
        val end = Geo.destination(gate, 90.0, 3000.0)
        val engine = engine(makeRadar(id = "s", kind = Kind.STRETCH, role = Role.AVERAGE_SPEED_SECTION, start = gate, end = end, bearing = 90.0))
        val out = drive(engine, straightFixes(end, 270.0, 30.0, 1200.0, 4000.0))
        assertEquals(listOf<AlertEvent.Kind>(AlertEvent.Kind.Warn(Level.VISUAL)), out.map { it.kind }, "shown once, not on every fix")
        val back = drive(engine, straightFixes(gate, 90.0, 30.0, 1200.0, 3500.0, start = t0.plusSeconds(240.0)))
        assertEquals(listOf(AlertEvent.Kind.StretchEntered, AlertEvent.Kind.StretchExited(StretchExitReason.FAR_GATE)), back.map { it.kind })
    }

    /// The second radar fires inside the 8 s gap and is shown; once the gap is over it is spoken, once.
    @Test
    fun aRadarDemotedByThePacingGapIsSpokenAfterIt() {
        val engine = engine(makeRadar(id = "a", start = gate), makeRadar(id = "b", start = Geo.destination(gate, 90.0, 120.0)))
        val log = straightFixes(gate, 90.0, 25.0, 1000.0, 400.0).flatMap { fix -> engine.ingest(fix).map { fix.timestamp to it } }
        val a = log.first { it.second.radar?.id == "a" }
        val b = log.filter { it.second.radar?.id == "b" }
        assertEquals(listOf(Level.VISUAL, Level.FULL), levels(b.map { it.second }))
        assertNull(b[0].second.phrase)
        assertNotNull(b[1].second.phrase)
        assertEquals(Thresholds.pacingSeconds, b[1].first.secondsSince(a.first))
    }

    /// Under 60 m the sentence would end after the radar, so a gap that ends there upgrades nothing.
    @Test
    fun noUpgradeWhenTheGapEndsTooClose() {
        val ledger = PassLedger().upsert(PassLedger.Entry(id = "b", firedAt = t0, level = Level.VISUAL, paced = true))
        val fixes = straightFixes(gate, 90.0, 20.0, 95.0, 0.0)
        assertEquals(emptyList<Level>(), levels(drive(engine(makeRadar(id = "b", start = gate), ledger = ledger), fixes)))
    }

    /// The radar the combined sentence named was heard: it is not said again after the gap.
    @Test
    fun theRadarNamedInTheCombinedSentenceIsNotRepeated() {
        val engine = AlertEngine(Fixtures.store, PassLedger(), locale = Fixtures.es)
        assertEquals(listOf(Level.FULL, Level.VISUAL), levels(drive(engine, Vector.load("pair-123m-same-fix").fixList)))
    }

    /// No speed and no course on any fix, at 120 km/h: both come from the positions, and the warn distance is the one of
    /// 120 km/h, not the 300 m floor.
    @Test
    fun aWarningWithNeitherSpeedNorCourseFromThePlatform() {
        val fixes = straightFixes(gate, 90.0, 33.3, 1500.0, 200.0).map { it.copy(speed = null, course = null) }
        val events = drive(engine(makeRadar(id = "r", start = gate)), fixes)
        assertEquals(listOf(Level.FULL), levels(events))
        assertEquals(833.0, events.first().distance!!, 50.0)
    }

    /// One fix every eight seconds, no course: the previous fix is outside the 5 s window of the 1 Hz case.
    @Test
    fun sparseFixesStillGetACourseAndAWarning() {
        val sparse = straightFixes(gate, 90.0, 25.0, 2000.0, 200.0, courseInFix = false).filterIndexed { i, _ -> i % 8 == 0 }
        assertEquals(listOf(Level.FULL), levels(drive(engine(makeRadar(id = "r", start = gate)), sparse)))
        assertEquals(5.0, AlertEngine.courseWindow(null))
        assertEquals(5.0, AlertEngine.courseWindow(1.0))
        assertEquals(20.0, AlertEngine.courseWindow(10.0))
        assertEquals(30.0, AlertEngine.courseWindow(300.0), "a tunnel does not stretch it for ever")
    }

    @Test
    fun sparseFixesAtWalkingPaceGetNoCourse() {
        val engine = engine(makeRadar(id = "r", start = gate))
        for (fix in straightFixes(gate, 90.0, 1.4, 280.0, 0.0, courseInFix = false).filterIndexed { i, _ -> i % 15 == 0 }) {
            assertTrue(engine.ingest(fix).isEmpty())
            assertNull(engine.snapshot.courseDegrees)
        }
    }

    /// A download lands between the warning and the radar: the warning is not repeated, the pass is still seen, and a
    /// radar that only the new feed has warns.
    @Test
    fun aFeedSwappedMidDriveKeepsWhatFired() {
        val old = makeRadar(id = "old", start = gate)
        val engine = engine(old)
        val events = mutableListOf<AlertEvent>()
        for ((i, fix) in straightFixes(gate, 90.0, 25.0, 1000.0, 3300.0).withIndex()) {
            events += engine.ingest(fix)
            if (i == 20) {
                assertEquals(listOf(Level.FULL), levels(events))
                val closed = engine.replace(RadarStore(listOf(old, makeRadar(id = "new", start = Geo.destination(gate, 90.0, 3000.0)))))
                assertTrue(closed.isEmpty(), "the warned radar is still in the feed")
            }
        }
        assertEquals(listOf("warn old", "passed old", "warn new", "passed new"), events.map { "${if (it.kind == AlertEvent.Kind.Passed) "passed" else "warn"} ${it.radar?.id}" })
    }

    @Test
    fun aFiredRadarTheNewFeedDroppedIsClosed() {
        val engine = engine(makeRadar(id = "old", start = gate))
        drive(engine, straightFixes(gate, 90.0, 25.0, 1000.0, 0.0).take(20))
        val before = engine.ledger.entry("old") ?: error("never fired")
        assertNull(before.passedAt)
        val closed = engine.replace(RadarStore(emptyList()))
        assertNotNull(engine.ledger.entry("old")?.passedAt)
        assertEquals(listOf("old"), closed.filter { it.kind == AlertEvent.Kind.Passed }.map { it.radar?.id }, "the surfaces take its notification down")
        assertNull(closed.single().phrase, "silently")
        assertNotEquals(DrivePhase.PASSED, engine.snapshot.content.phase, "nobody drove past it")
        assertTrue(engine.replace(RadarStore(emptyList())).isEmpty(), "once")
    }

    @Test
    fun aPacedFireUpgradesOnceAndAnOppositeOneDoesNotSpendTheMonitoredFlow() {
        val tracker = PassTracker(PassLedger())
        tracker.fire("paced", Level.VISUAL, t0, paced = true)
        assertTrue(tracker.canUpgradePaced("paced"))
        tracker.upgrade("paced")
        assertEquals(Level.FULL, tracker.ledger.entry("paced")?.level)
        assertFalse(tracker.canUpgradePaced("paced"), "once")
        tracker.fire("other", Level.VISUAL, t0, opposite = true)
        assertFalse(tracker.canFire("other", t0.plusSeconds(60.0)), "the visual row does not repeat")
        assertTrue(tracker.firedOpposite("other"))
        tracker.fire("other", Level.FULL, t0.plusSeconds(120.0))
        assertFalse(tracker.firedOpposite("other"), "the full warning spends the pass")
    }

    // Speed from the positions, and the detector that reads it.

    private fun fix(seconds: Double, metres: Double, speed: Double? = null, accuracy: Double = 5.0, stationary: Boolean = false) =
        makeFix(Geo.destination(gate, 90.0, metres), t0.plusSeconds(seconds), speed = speed, course = null, accuracy = accuracy, stationary = stationary)

    @Test
    fun theSpeedComesFromThePositionsOnlyWhenThePlatformGivesNone() {
        val e = SpeedEstimator()
        assertNull(SpeedEstimator().speed(fix(0.0, 0.0)), "one position says nothing")
        assertEquals(3.0, e.speed(fix(0.0, 0.0, speed = 3.0)))
        assertEquals(20.0, e.speed(fix(10.0, 200.0))!!, 0.1)
        val coarse = SpeedEstimator()
        coarse.speed(fix(0.0, 0.0, accuracy = 500.0))
        assertNull(coarse.speed(fix(10.0, 300.0, accuracy = 500.0)), "movement inside the GPS error")
        val jump = SpeedEstimator()
        jump.speed(fix(0.0, 0.0))
        assertNull(jump.speed(fix(1.0, 900.0)), "a position jump is not a car")
        val stops = SpeedEstimator()
        for (s in 0 until 10) stops.speed(fix(s.toDouble(), s * 20.0))
        var last: Double? = null
        for (s in 10 until 40) last = stops.speed(fix(s.toDouble(), 180.0))
        assertTrue(last!! < Thresholds.pauseSlowSpeedMps, "the figure falls when the car stops: $last")
    }

    @Test
    fun aClockStepBackStartsANewSpeedBaseline() {
        val estimator = SpeedEstimator()
        estimator.speed(fix(600.0, 0.0))
        assertEquals(20.0, estimator.speed(fix(610.0, 200.0))!!, 0.1)
        assertNull(estimator.speed(fix(10.0, 300.0)))
        assertEquals(15.0, estimator.speed(fix(20.0, 450.0))!!, 0.1)
    }

    @Test
    fun aDriveStartsFromPositionsWhenTheSpeedIsMissing() {
        val moving = DrivingDetector()
        assertEquals(1, (0 until 8).map { moving.ingest(fix(it.toDouble(), it * 10.0)) }.count { it == DriveSignal.STARTED })
        val wander = DrivingDetector()
        for (s in 0 until 60) {
            val here = Geo.destination(gate, (s * 97 % 360).toDouble(), 5.0)
            assertEquals(DriveSignal.NONE, wander.ingest(makeFix(here, t0.plusSeconds(s.toDouble()), speed = null, course = null)), "GPS wander is no drive")
        }
    }

    /// A parked phone jumping between two places 20 m apart, both inside its 10 m accuracy of where it is.
    @Test
    fun jitterInsideTheAccuracyOfBothFixesIsNotADrive() {
        val d = DrivingDetector()
        val e = SpeedEstimator()
        for (s in 0 until 60) {
            val f = fix(s * 2.0, if (s % 2 == 0) 9.9 else -9.9, accuracy = 10.0)
            assertEquals(DriveSignal.NONE, d.ingest(f), "$s")
            assertTrue((e.speed(f) ?: 0.0) < Thresholds.resumeSpeedMps, "$s")
        }
        val moving = DrivingDetector()
        assertTrue((0 until 15).any { moving.ingest(fix(it * 2.0, it * 20.0, accuracy = 10.0)) == DriveSignal.STARTED }, "10 m/s at the same accuracy is a drive")
    }

    /// A STILL flag that outlived the stop: 15 m/s starts and keeps the drive; standing still with the flag pauses it.
    @Test
    fun aStaleStillFlagNeverPausesAMovingCar() {
        val d = DrivingDetector()
        val signals = (0 until 30).map { d.ingest(fix(it.toDouble(), it * 15.0, speed = 15.0, stationary = true)) }
        assertEquals(DriveSignal.STARTED, signals[2])
        assertTrue(signals.drop(3).all { it == DriveSignal.NONE }, "$signals")
        assertEquals(DriveSignal.PAUSED, d.ingest(fix(30.0, 435.0, speed = 0.0, stationary = true)))
    }
}
