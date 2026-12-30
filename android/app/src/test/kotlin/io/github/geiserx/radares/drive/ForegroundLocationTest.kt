// SPDX-License-Identifier: GPL-3.0-or-later
//
// The position while the app is open: where it is kept, when it arms the parked fence, and when it starts a drive.

package io.github.geiserx.radares.drive

import android.content.Context
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.google.android.gms.location.Priority
import io.github.geiserx.radares.core.model.Coordinate
import io.github.geiserx.radares.core.model.Fix
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.time.Duration
import java.time.Instant

@RunWith(RobolectricTestRunner::class)
class ForegroundLocationTest {
    private class FakeSource : PositionSource {
        var onFix: ((Fix) -> Unit)? = null
        var asked = 0
        override fun once(onFix: (Fix) -> Unit) { asked++ }
        var subscribed = 0
        var refuse: (() -> Unit)? = null
        override fun subscribe(onFix: (Fix) -> Unit, onFailure: () -> Unit) {
            subscribed++
            this.onFix = onFix
            refuse = onFailure
        }
        override fun stop() { onFix = null }
    }

    private val prefs = ApplicationProvider.getApplicationContext<Context>().getSharedPreferences("location-test", Context.MODE_PRIVATE)
    private val source = FakeSource()
    private var now = Instant.parse("2026-12-24T10:00:00Z")
    private var permitted = true
    private var driveOn = false
    private var fence: Coordinate? = null
    private var registrationWorks = true
    private val armed = mutableListOf<Coordinate>()
    private var drives = 0
    private val notes = mutableListOf<String>()

    private fun location() = ForegroundLocation(
        source, prefs, { permitted }, { driveOn }, { fence }, { fence = it.takeIf { registrationWorks }; armed += it }, { drives++ }, { now }, { notes += it },
    )

    /** Time goes by with no fix. */
    private fun idle(seconds: Long) {
        now = now.plusSeconds(seconds)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(seconds))
    }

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
        assertEquals("approximate location gives no better: the map opens there and not in Madrid", home, location.lastKnown.value)
    }

    @Test
    fun aVagueFixReplacesTheKnownPlaceOnlyFromFurtherThanItsError() {
        val location = location()
        location.receive(fix())
        now = now.plusSeconds(2)
        location.receive(fix(Coordinate(41.66, -0.88), accuracy = 2000.0))
        assertEquals("1.1 km away with a 2 km error", home, location.lastKnown.value)
        now = now.plusSeconds(2)
        val valencia = Coordinate(39.47, -0.38)
        location.receive(fix(valencia, accuracy = 2000.0))
        assertEquals(valencia, location.lastKnown.value)
    }

    @Test
    fun aCachedLocationReplacesThePlaceOfAnEarlierVisitButNotALivePosition() {
        prefs.edit().putLong(ForegroundLocation.KEY_LAT, 40.4.toRawBits()).putLong(ForegroundLocation.KEY_LON, (-3.7).toRawBits()).commit()
        val location = location()
        location.receive(fix(age = 3600))
        assertEquals(home, location.lastKnown.value)
        location.receive(fix())
        location.receive(fix(Coordinate(39.47, -0.38), age = 600))
        assertEquals("the live position is newer", home, location.lastKnown.value)
    }

    @Test
    fun theRequestsAnswerIndoorsWithoutWaitingForGps() {
        val updates = FusedPositionSource.updatesRequest()
        assertFalse(updates.isWaitForAccurateLocation)
        assertEquals(Priority.PRIORITY_HIGH_ACCURACY, updates.priority)
        assertEquals(Priority.PRIORITY_BALANCED_POWER_ACCURACY, FusedPositionSource.currentRequest().priority)
    }

    @Test
    fun anOldCachedLocationOnlySaysWhereTheMapOpens() {
        val location = location()
        location.receive(fix(age = 3600))
        assertNull(location.fix.value)
        assertEquals(0, armed.size)
        assertEquals(home, location.lastKnown.value)
    }

    @Test
    fun theLastPositionSurvivesTheProcess() {
        location().receive(fix())
        assertEquals(home, location().lastKnown.value)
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

    @Test
    fun aFixExpiresWhileTheMapStaysOpenAndTheNextOneBringsItBack() {
        val location = location()
        location.start()
        source.onFix!!(fix())
        idle(110)
        assertEquals("still fresh", home, location.fix.value?.coordinate)
        idle(20)
        assertNull(location.fix.value)
        assertEquals("the map still knows where to open", home, location.lastKnown.value)
        source.onFix!!(fix())
        assertEquals(home, location.fix.value?.coordinate)
        idle(130)
        assertNull("it expires every time, not once", location.fix.value)
    }

    @Test
    fun nothingRunsOnceTheMapIsGone() {
        val location = location()
        location.start()
        location.start()
        location.stop()
        assertTrue(shadowOf(Looper.getMainLooper()).isIdle)
        assertEquals(Duration.ZERO, shadowOf(Looper.getMainLooper()).nextScheduledTaskTime)
    }

    @Test
    fun aFenceThatFailedToRegisterIsTriedAgainLessAndLessOften() {
        registrationWorks = false
        val location = location()
        val tries = mutableListOf<Int>()
        for (second in 0..220 step 2) {
            val before = armed.size
            location.receive(fix())
            if (armed.size > before) tries += second
            now = now.plusSeconds(2)
        }
        assertEquals("30 s, 60 s, 120 s apart", listOf(0, 30, 90, 210), tries)
        registrationWorks = true
        repeat(300) { location.receive(fix()); now = now.plusSeconds(2) }
        assertEquals("one more try registers it, and then it stays", 5, armed.size)
    }

    @Test
    fun onlyARegisteredFenceCountsAsArmed() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        // Robolectric grants nothing, so the registration is refused.
        WakeUps.armFence(context, home)
        assertEquals("the place is kept for the next try", home, WakeUps.parkedPosition(context))
        assertNull(WakeUps.armedFence(context))
        WakeUps.prefs(context).edit().putString(WakeUps.KEY_FENCE_RESULT, WakeUps.OK).commit()
        assertEquals(home, WakeUps.armedFence(context))
        WakeUps.armFence(context, Coordinate(41.70, -0.88))
        assertNull("an earlier success says nothing about the new fence", WakeUps.armedFence(context))
    }

    @Test
    fun anOlderCachedFixNeverOverwritesANewerRememberedPosition() {
        val newer = Coordinate(41.65, -0.89)
        val older = Coordinate(37.98, -1.13)
        val location = location()
        location.receive(fix(at = newer, age = 300))
        assertEquals(newer, location.lastKnown.value)
        location.receive(fix(at = older, age = 600))
        assertEquals("reverse delivery keeps the newer cached place", newer, location.lastKnown.value)

        // Survives restart via preferences too.
        val restarted = location()
        restarted.receive(fix(at = older, age = 600))
        assertEquals("restored timestamp rejects older cached delivery", newer, restarted.lastKnown.value)
    }

    @Test
    fun aRoughFixInsideAFreshGpsFixErrorCircleDoesNotMoveTheDot() {
        val location = location()
        location.receive(fix(at = home, accuracy = 8.0))
        assertEquals(home, location.fix.value?.coordinate)
        now = now.plusSeconds(5)
        val rough = Coordinate(41.652, -0.892) // ~1 km away, inside 1500 m error circle
        location.receive(fix(at = rough, accuracy = 1500.0))
        assertEquals("rough balanced fix does not yank the dot", home, location.fix.value?.coordinate)
    }

    @Test
    fun aFreshFixBehindTheRememberedTimeShowsTheDotButMovesNeitherThePlaceNorTheFence() {
        val newer = Coordinate(41.65, -0.89)
        val older = Coordinate(37.98, -1.13)
        location().receive(fix(at = newer, age = 10))
        armed.clear()
        fence = null

        val restarted = location()
        restarted.receive(fix(at = older, age = 90))
        assertEquals("the remembered time may come from another clock: a fresh fix is still a position", older, restarted.fix.value?.coordinate)
        assertEquals("remembered place stays at newer fix", newer, restarted.lastKnown.value)
        assertEquals("older cached fix does not move the parked fence", 0, armed.size)
    }

    @Test
    fun stoppingFlushesStationaryTimestampSoAnOlderFixAfterRestartMovesNoPlaceOrFence() {
        val other = Coordinate(37.98, -1.13)
        val location = location()
        location.start()
        location.receive(fix(at = home)) // t=0
        now = now.plusSeconds(50)
        location.receive(fix(at = home)) // t=50, stationary (<50 m)
        location.stop()
        armed.clear()
        fence = null

        val restarted = location()
        restarted.receive(fix(at = other, age = 20)) // t=30
        assertEquals("the fix from t=30 is older than the t=50 that stop() flushed", home, restarted.lastKnown.value)
        assertEquals(0, armed.size)
    }

    @Test
    fun aRefusedRequestIsMadeAgainLessAndLessOftenUntilTheMapGoes() {
        val location = location()
        assertTrue(location.start())
        assertEquals(1, source.subscribed)
        for ((tries, wait) in listOf(5L, 10L, 20L, 40L, 60L, 60L).withIndex()) {
            source.refuse!!()
            idle(wait - 1)
            assertEquals(tries + 1, source.subscribed)
            idle(1)
            assertEquals("after $wait s", tries + 2, source.subscribed)
        }
        idle(300)
        assertEquals("a request that was not refused stays", 7, source.subscribed)
        assertEquals("the current location is asked for once", 1, source.asked)
        source.refuse!!()
        location.stop()
        idle(300)
        assertEquals(7, source.subscribed)
    }

    @Test
    fun startSaysWhetherItStarted() {
        permitted = false
        assertFalse(location().start())
        permitted = true
        assertTrue(location().start())
    }

    @Test
    fun aRejectedFixIsLoggedWithItsAgeAtMostOnceAMinute() {
        val location = location()
        location.receive(fix(age = 3600))
        location.receive(fix(age = 3600))
        assertEquals(listOf("fix rejected, too old: 3600 s old, 10 m"), notes)
        location.receive(fix())
        location.receive(fix(age = 30))
        location.receive(fix(age = 30))
        assertEquals("another reason has its own row", 2, notes.size)
        now = now.plusSeconds(61)
        location.receive(fix(age = 3600))
        assertEquals(3, notes.size)
        assertFalse("no position in the log", notes.any { it.contains("41.6") })
    }

    /** The phone corrects its clock by ten minutes: the fix shown is then from the future, and must not hold back the next. */
    @Test
    fun aClockSetBackDoesNotFreezeTheDot() {
        val location = location()
        location.receive(fix())
        now = now.minusSeconds(600)
        val here = Coordinate(41.70, -0.80)
        location.receive(fix(here))
        assertEquals(here, location.fix.value?.coordinate)
    }

    @Test
    fun aStoredTimestampInTheFutureDoesNotBlockLaterUpdates() {
        val oldPlace = Coordinate(37.98, -1.13)
        prefs.edit()
            .putLong(ForegroundLocation.KEY_LAT, oldPlace.latitude.toRawBits())
            .putLong(ForegroundLocation.KEY_LON, oldPlace.longitude.toRawBits())
            .putLong(ForegroundLocation.KEY_AT, now.plusSeconds(3600).toEpochMilli())
            .commit()
        val location = location()
        location.receive(fix(at = home))
        assertEquals(home, location.fix.value?.coordinate)
        assertEquals(home, location.lastKnown.value)
        assertEquals(now.toEpochMilli(), prefs.getLong(ForegroundLocation.KEY_AT, 0))
    }
}
