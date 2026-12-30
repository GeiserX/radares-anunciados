// SPDX-License-Identifier: GPL-3.0-or-later
//
// When a location was taken: from its age on the clock that never jumps, whatever its wall-clock time says.

package io.github.geiserx.radares.drive

import android.location.Location
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
class LocationTimeTest {
    private val now = Instant.parse("2026-12-30T10:00:00Z")
    private val elapsed = 5_000_000_000_000L

    private fun location(time: Long, ageSeconds: Long) = Location("gps").apply {
        this.time = time
        elapsedRealtimeNanos = elapsed - ageSeconds * 1_000_000_000
    }

    private fun timeOf(location: Location) = FusedLocationSource.toFix(location, stationary = false, { now }, { elapsed }).timestamp

    @Test
    fun theWallClockTimeOfALocationIsNotRead() {
        val taken = now.minusSeconds(3)
        assertEquals("no time at all", taken, timeOf(location(0, 3)))
        assertEquals("ten minutes behind", taken, timeOf(location(now.minusSeconds(600).toEpochMilli(), 3)))
        assertEquals("ten minutes ahead", taken, timeOf(location(now.plusSeconds(600).toEpochMilli(), 3)))
        assertEquals("an old one is still old", now.minusSeconds(3600), timeOf(location(now.toEpochMilli(), 3600)))
    }

    @Test
    fun aLocationIsNeverFromTheFuture() = assertEquals(now, timeOf(location(0, -2)))

    @Test
    fun withoutAnElapsedTimeTheWallClockIsAllThereIs() {
        val at = now.minusSeconds(42)
        assertEquals(at, timeOf(Location("gps").apply { time = at.toEpochMilli() }))
    }

    @Test
    fun theSameLocationAgainIsARepeatAndTheNextOneIsNot() {
        val repeats = RepeatFilter()
        assertFalse(repeats.isRepeat(location(0, 3)))
        assertTrue("another time stamp, the same moment", repeats.isRepeat(location(99, 3)))
        assertFalse(repeats.isRepeat(location(0, 1)))
        val unknown = Location("gps")
        assertFalse(repeats.isRepeat(unknown))
        assertFalse("no elapsed time: nothing to compare", repeats.isRepeat(unknown))
    }
}
