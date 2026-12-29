// SPDX-License-Identifier: GPL-3.0-or-later
//
// The drive service's rules, through the DriveController it hosts: the probe, the motion start, walking, the
// pause timer, and the parked fence re-armed at every way out.

package io.github.geiserx.radares.drive

import io.github.geiserx.radares.Fixtures
import io.github.geiserx.radares.RecordingEvents
import io.github.geiserx.radares.core.engine.AlertEngine
import io.github.geiserx.radares.core.engine.PassLedger
import io.github.geiserx.radares.core.feed.RadarStore
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import io.github.geiserx.radares.core.model.Kind
import io.github.geiserx.radares.core.model.Radar
import io.github.geiserx.radares.core.model.Role
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.time.Instant

class DriveServiceTest {
    private var now = Instant.parse("2026-10-07T08:00:00Z")
    private val events = RecordingEvents()
    private val fences = mutableListOf<Coordinate>()
    private val fenceFixes = mutableListOf<Fix>()
    private var stops = 0
    private var ledgerWrites = 0
    private var inVehicle = false

    private val controller = DriveController(
        clock = { now },
        engineFactory = { AlertEngine(Fixtures.store, PassLedger()) },
        sink = { _, _ -> },
        events = events,
        ledgerSaver = { ledgerWrites++ },
        armFence = { fences += it.coordinate; fenceFixes += it },
        stopService = { stops++ },
        recentInVehicle = { inVehicle },
    )

    private val start = Coordinate(41.0, -3.0)

    private fun fix(i: Int, speed: Double, stationary: Boolean = false) = Fix(
        coordinate = Coordinate(start.latitude + i * 0.0001, start.longitude),
        timestamp = now, speed = speed, course = 0.0, horizontalAccuracy = 5.0, isStationary = stationary,
    )

    private fun second(i: Int, speed: Double, stationary: Boolean = false) {
        now = now.plusSeconds(1)
        controller.onFix(fix(i, speed, stationary))
        controller.onTick()
    }

    @Test
    fun aFenceWakeWithoutDrivingTimesOutReArmsTheFenceAndStops() {
        controller.onWake(Wake.Fence)
        assertTrue(controller.state is DriveController.State.Probing)
        var last = 0
        while (controller.state != DriveController.State.Idle && last < 120) second(++last, speed = 1.0)
        assertEquals(60, last, "the probe lasts Thresholds.probeSeconds")
        assertTrue("probe:timeout" in events.rows, events.rows.toString())
        assertEquals(1, stops)
        assertEquals(fix(last, 1.0).coordinate, fences.single(), "the fence is re-armed where the phone is")
    }

    @Test
    fun theProbeStartsADriveAfterThreeFastFixes() {
        controller.onWake(Wake.Fence)
        second(1, 7.0)
        second(2, 7.0)
        assertTrue(controller.state is DriveController.State.Probing)
        second(3, 7.0)
        assertEquals(DriveController.State.Driving, controller.state)
        assertTrue("probe:driving" in events.rows)
        assertEquals(0, stops)
    }

    @Test
    fun anInVehicleTransitionStartsTheDriveAtOnce() {
        controller.onWake(Wake.InVehicle)
        assertEquals(DriveController.State.Driving, controller.state)
        assertEquals(listOf("wakeup:in_vehicle", "probe:driving", "driveStarted"), events.rows)
    }

    @Test
    fun aFenceWakeAfterARecentInVehicleTransitionStartsAtOnce() {
        inVehicle = true
        controller.onWake(Wake.Fence)
        assertEquals(DriveController.State.Driving, controller.state)
    }

    @Test
    fun walkingEndsTheDriveAndReArmsTheFenceAtTheLastFix() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..20) second(i, 15.0)
        controller.onWake(Wake.OnFoot)
        assertEquals(DriveController.State.Idle, controller.state)
        assertTrue("driveEnded:on_foot" in events.rows, events.rows.toString())
        assertEquals(fix(20, 15.0).coordinate, fences.single())
        assertEquals(1, stops)
        assertTrue(ledgerWrites >= 1, "the ledger is written at drive end")
    }

    @Test
    fun walkingWhileProbingIsNoDrive() {
        controller.onWake(Wake.Fence)
        second(1, 1.0)
        controller.onWake(Wake.OnFoot)
        assertEquals(DriveController.State.Idle, controller.state)
        assertTrue("probe:idle" in events.rows)
        assertEquals(1, stops)
    }

    @Test
    fun aPauseOverTenMinutesEndsTheDriveAndProbesAgain() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..5) second(i, 15.0)
        second(6, 0.0, stationary = true)
        // The detector counts its own three fast fixes before its pause rules apply; the stationary flag pauses.
        assertTrue(controller.state is DriveController.State.Paused, controller.state.toString())
        now = now.plusSeconds(10 * 60)
        controller.onTick()
        assertTrue("driveEnded:pause_over" in events.rows, events.rows.toString())
        assertTrue(controller.state is DriveController.State.Probing, "the service probes again, it does not stop")
        assertEquals(0, stops)
        assertEquals(1, fences.size, "the fence is re-armed at drive end")
        // The car leaves: three fast fixes start the next drive with no fence exit and no new transition.
        second(7, 15.0)
        second(8, 15.0)
        second(9, 15.0)
        assertEquals(DriveController.State.Driving, controller.state)
        assertEquals(2, events.rows.count { it == "driveStarted" })
        assertEquals(0, stops)
    }

    @Test
    fun aPauseOverTenMinutesThatStaysParkedStopsOnTheNextStationaryFix() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..5) second(i, 15.0)
        for (i in 0..(10 * 60 + 1)) second(6, 0.0, stationary = true)
        assertEquals(DriveController.State.Idle, controller.state)
        assertTrue("driveEnded:pause_over" in events.rows, events.rows.toString())
        assertTrue("probe:idle" in events.rows, events.rows.toString())
        assertEquals(1, stops)
    }

    @Test
    fun aStationaryFixEndsTheProbeAtOnce() {
        controller.onWake(Wake.Fence)
        second(1, 0.5)
        second(2, 0.0, stationary = true)
        assertEquals(DriveController.State.Idle, controller.state)
        assertEquals(listOf("wakeup:fence", "probe:idle"), events.rows)
        assertEquals(1, stops)
        assertEquals(fix(2, 0.0).coordinate, fences.single(), "the fence is re-armed where the phone rests")
    }

    @Test
    fun aResumeWithinTenMinutesContinuesTheSameDrive() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..5) second(i, 15.0)
        for (i in 0..60) second(6, 0.0, stationary = true)
        second(7, 10.0)
        assertEquals(DriveController.State.Driving, controller.state)
        assertTrue("driveResumed" in events.rows)
        assertEquals(0, stops)
    }

    @Test
    fun aStaleStillAtRoadSpeedNeitherPausesTheDriveNorEndsTheProbe() {
        controller.onWake(Wake.Fence)
        second(1, 15.0, stationary = true)
        second(2, 15.0, stationary = true)
        assertTrue(controller.state is DriveController.State.Probing, controller.state.toString())
        second(3, 15.0, stationary = true)
        assertEquals(DriveController.State.Driving, controller.state)
        for (i in 4..60) second(i, 15.0, stationary = true)
        assertEquals(DriveController.State.Driving, controller.state)
        assertTrue("drivePaused" !in events.rows, events.rows.toString())
        assertEquals(0, stops)
    }

    @Test
    fun aFalseInVehicleThatNeverMovesEndsAfterThreeMinutes() {
        controller.onWake(Wake.InVehicle)
        var last = 0
        while (controller.state != DriveController.State.Idle && last < 600) {
            now = now.plusSeconds(1)
            controller.onFix(fix(0, 0.4))
            controller.onTick()
            last++
        }
        assertEquals(180, last)
        assertTrue("driveEnded:never_moved" in events.rows, events.rows.toString())
        assertEquals(1, stops)
        assertEquals(1, fences.size, "the next drive has a fence to leave")
    }

    @Test
    fun aDriveThatMovedIsNotEndedByTheNeverMovedRule() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..10) second(i, 15.0)
        // Four minutes of a jam: below road speed, not still.
        for (i in 1..240) second(10 + i, 2.0)
        assertTrue(events.rows.none { it.startsWith("driveEnded") }, events.rows.toString())
        assertEquals(0, stops)
    }

    @Test
    fun aDriveWithoutAnyFixEnds() {
        controller.onWake(Wake.InVehicle)
        for (i in 1..5) second(i, 15.0)
        var seconds = 0
        while (controller.driveOn && seconds < 1200) {
            now = now.plusSeconds(1)
            controller.onTick()
            seconds++
        }
        assertEquals(600, seconds)
        assertTrue("driveEnded:no_fixes" in events.rows, events.rows.toString())
        assertEquals(1, stops)
    }

    @Test
    fun theOpenAppSeeingAMovingCarStartsTheDriveAtOnce() {
        controller.onWake(Wake.Foreground)
        assertEquals(DriveController.State.Driving, controller.state)
        assertEquals("wakeup:foreground", events.rows.first())
    }

    @Test
    fun aDriveTheOpenAppConfirmedOutlivesSlowTraffic() {
        controller.onWake(Wake.Foreground)
        for (i in 1..400) second(i, 2.0)
        assertEquals(DriveController.State.Driving, controller.state, events.rows.toString())
        assertEquals(0, stops)
        // Its pause rules apply from the first fix.
        second(401, 0.0, stationary = true)
        assertTrue(controller.state is DriveController.State.Paused, controller.state.toString())
    }

    @Test
    fun theOpenAppConfirmsADriveATransitionStarted() {
        controller.onWake(Wake.InVehicle)
        second(1, 2.0)
        controller.onWake(Wake.Foreground)
        for (i in 2..400) second(i, 2.0)
        assertEquals(DriveController.State.Driving, controller.state, events.rows.toString())
        assertEquals(1, events.rows.count { it == "driveStarted" })
    }

    @Test
    fun aFeedDownloadedMidDriveIsReadFromTheNextFix() {
        controller.onWake(Wake.InVehicle)
        val radar = Radar(
            id = "new", kind = Kind.FIXED, role = Role.POINT, start = Coordinate(start.latitude + 0.009, start.longitude),
            name = "new", source = "dgt", attribution = "DGT",
        )
        for (i in 1..5) second(i, 15.0)
        assertEquals(null, controller.snapshot.next)
        controller.replaceStore(RadarStore(listOf(radar)))
        for (i in 6..60) second(i, 15.0)
        assertEquals("new", controller.snapshot.next?.id)
    }

    @Test
    fun endingADriveOnNoFixesPassesTheLastFixAcquisitionTimestampToArmFence() {
        controller.onWake(Wake.Foreground)
        second(1, 15.0)
        val lastFixTime = now
        // Ten minutes pass without another fix; the drive times out.
        now = now.plusSeconds(601)
        controller.onTick()
        assertEquals(1, fenceFixes.size)
        assertEquals(lastFixTime, fenceFixes.single().timestamp)
    }
}
