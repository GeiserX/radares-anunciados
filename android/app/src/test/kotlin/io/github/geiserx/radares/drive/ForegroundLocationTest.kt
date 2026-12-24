// SPDX-License-Identifier: GPL-3.0-or-later
//
// The position while the app is open: where it is kept, when it arms the parked fence, and when it starts a drive.

package io.github.geiserx.radares.drive

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
class ForegroundLocationTest {
    private class FakeSource : PositionSource {
        var onFix: ((Fix) -> Unit)? = null
        var asked = 0
        override fun once(onFix: (Fix) -> Unit) { asked++ }
        override fun subscribe(onFix: (Fix) -> Unit) { this.onFix = onFix }
        override fun stop() { onFix = null }
    }

    private val prefs = ApplicationProvider.getApplicationContext<Context>().getSharedPreferences("location-test", Context.MODE_PRIVATE)
    private val source = FakeSource()
    private var now = Instant.parse("2026-12-24T10:00:00Z")
    private var permitted = true
    private var driveOn = false
    private var fence: Coordinate? = null
    private val armed = mutableListOf<Coordinate>()
    private var drives = 0

    private fun location() = ForegroundLocation(
        source, prefs, { permitted }, { driveOn }, { fence }, { fence = it; armed += it }, { drives++ }, { now },
    )

    private val home = Coordinate(41.65, -0.88)

    private fun fix(at: Coordinate = home, speed: Double? = 0.0, accuracy: Double = 10.0, age: Long = 0) =
        Fix(at, now.minusSeconds(age), speed, null, accuracy)

    @Test
    fun theFirstGoodFixArmsTheFirstFenceAndOneNearbyDoesNotMoveIt() {
        val location = location()
        location.start()
        source.onFix!!(fix())
        assertEquals(listOf(home), armed)
        assertEquals(home, location.fix.value?.coordinate)
        now = now.plusSeconds(2)
        source.onFix!!(fix(Coordinate(41.6505, -0.88)))
        assertEquals("55 m away: the same place", 1, armed.size)
    }

    @Test
    fun aFenceLeftElsewhereMovesToThePhone() {
        fence = Coordinate(41.60, -0.88)
        location().receive(fix())
        assertEquals(listOf(home), armed)
    }

    @Test
    fun aVagueFixShowsOnTheMapButArmsNothing() {
        val location = location()
        location.receive(fix(accuracy = 2000.0))
        assertEquals(home, location.fix.value?.coordinate)
        assertEquals(0, armed.size)
        assertNull(location.lastKnown)
    }

    @Test
    fun anOldCachedLocationOnlySaysWhereTheMapOpens() {
        val location = location()
        location.receive(fix(age = 3600))
        assertNull(location.fix.value)
        assertEquals(0, armed.size)
        assertEquals(home, location.lastKnown)
    }

    @Test
    fun theLastPositionSurvivesTheProcess() {
        location().receive(fix())
        assertEquals(home, location().lastKnown)
    }

    @Test
    fun threeFastFixesStartTheDriveOnceAndArmNoFence() {
        val location = location()
        repeat(2) { location.receive(fix(speed = 15.0)); now = now.plusSeconds(2) }
        assertEquals(0, drives)
        location.receive(fix(speed = 15.0))
        assertEquals(1, drives)
        assertEquals(0, armed.size)
    }

    @Test
    fun aSlowFixBreaksTheRunAndADriveInProgressStartsNoOther() {
        val location = location()
        for (speed in listOf(15.0, 15.0, 1.0, 15.0, 15.0)) { location.receive(fix(speed = speed)); now = now.plusSeconds(2) }
        assertEquals(0, drives)
        driveOn = true
        repeat(5) { location.receive(fix(speed = 15.0)); now = now.plusSeconds(2) }
        assertEquals(0, drives)
    }

    @Test
    fun withoutThePermissionNothingIsAskedAndItStartsOnceGranted() {
        permitted = false
        val location = location()
        location.start()
        location.refresh()
        assertEquals(0, source.asked)
        permitted = true
        location.start()
        source.onFix!!(fix())
        assertEquals(home, location.fix.value?.coordinate)
        location.stop()
        assertNull(source.onFix)
    }
}
